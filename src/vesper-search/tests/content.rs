//! content.rs
//!
//! The content index (step 1a of the content-search plan): text normalisation across
//! scripts, the query builder, filters, the ranked and rowid reads, secure delete, the
//! application ids, re-keying after a names rebuild, and snippets.
//!
//! Author: Kayyleb
//! Created: 2026-12-21
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::cell::Cell;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use vesper_search::content::{self, Budget, CONTENT_ROWS, DocState, Identity, Shown};
use vesper_search::mime::MimeTable;
use vesper_search::query::parse;
use vesper_search::search::Hit;
use vesper_search::store::{self, Error, Stat, Store};

/// A names index with a content index attached, in a temporary folder, and files
/// added under the root `/r` (they need not exist: `keep` is always true here).
struct Index {
    t: TempDir,
    s: Store,
    root: i64,
    g: i64,
    next_ino: u64,
}

fn table() -> Arc<MimeTable> {
    Arc::new(MimeTable::parse(
        b"50:application/pdf:*.pdf\n50:text/plain:*.txt\n50:image/png:*.png\n",
        b"",
    ))
}

impl Index {
    fn new() -> Index {
        let t = TempDir::new();
        let s = Store::open_with(&t.path("index.sqlite"), table()).unwrap();
        s.attach_content(&t.path("content.sqlite")).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        Index {
            t,
            s,
            root,
            g,
            next_ino: 100,
        }
    }

    fn content_path(&self) -> PathBuf {
        self.t.path("content.sqlite")
    }

    fn dir(&mut self, parent: i64, name: &str) -> i64 {
        self.next_ino += 1;
        let st = Stat {
            dev: 1,
            is_dir: true,
            size: 0,
            mtime: 1000,
            ino: self.next_ino,
        };
        self.s.put(parent, name.as_bytes(), &st, self.g).unwrap().id
    }

    /// Adds file `name` in folder `parent` with `text`; returns its id.
    fn doc_in(&mut self, parent: i64, name: &str, text: &str) -> i64 {
        self.next_ino += 1;
        let st = Stat {
            dev: 1,
            is_dir: false,
            size: text.len() as i64,
            mtime: 1000 + self.next_ino as i64,
            ino: self.next_ino,
        };
        let id = self.s.put(parent, name.as_bytes(), &st, self.g).unwrap().id;
        let identity = Identity {
            dev: 1,
            ino: st.ino,
            size: st.size,
            mtime_ns: st.mtime * 1_000_000_000 + 123,
            ctime_ns: 0,
        };
        self.s.put_text(id, &identity, "text", 1, text).unwrap();
        id
    }

    fn doc(&mut self, name: &str, text: &str) -> i64 {
        self.doc_in(self.root, name, text)
    }

    fn find_with(&self, query: &str, budget: Budget) -> content::Found {
        content::search_content(&self.s, &parse(query), 20, &|_| true, budget).unwrap()
    }

    /// The file names a content search finds, in order.
    fn find(&self, query: &str) -> Vec<String> {
        names(&self.find_with(query, Budget::unlimited()).hits)
    }
}

fn names(hits: &[Hit]) -> Vec<String> {
    hits.iter()
        .map(|h| h.path.file_name().unwrap().to_string_lossy().into_owned())
        .collect()
}

fn sorted(mut v: Vec<String>) -> Vec<String> {
    v.sort();
    v
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

/// Another connection to a database, to look at it or change it behind the store's back.
fn raw(db: &Path) -> rusqlite::Connection {
    rusqlite::Connection::open(db).unwrap()
}

fn number(c: &rusqlite::Connection, sql: &str) -> i64 {
    c.query_row(sql, [], |r| r.get(0)).unwrap()
}

fn side(db: &Path, suffix: &str) -> PathBuf {
    let mut name = db.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

// ---- Normalisation agrees for documents and queries ----

/// One document per script; each is found by substrings of its own text (words,
/// several words, word starts of 4 or more characters, other case and accents) and
/// by nothing of another's.
#[test]
fn every_script_is_found_by_its_own_substrings() {
    let mut x = Index::new();
    let docs: &[(&str, &str, &[&str])] = &[
        (
            "latin.txt",
            "The quarterly invoice was approved by the finance committee.",
            &["invoice", "INVOICE", "quarterly committee", "approv", "Finance"],
        ),
        (
            "accented.txt",
            "Mon résumé décrit l'expérience à Zürich et São Paulo.",
            &[
                "résumé",
                "resume",
                "RESUME",
                "experience",
                "zurich",
                "sao paulo",
                "expér",
            ],
        ),
        (
            // The same words decomposed (e + U+0301): NFC makes them one form.
            "decomposed.txt",
            "Cre\u{301}me bru\u{302}le\u{301}e for dessert",
            &["crème brûlée", "creme", "brulee"],
        ),
        (
            // Greek and Korean decomposed: only NFC makes them the composed forms
            // (the tokenizer removes diacritics from Latin letters only).
            "decomposed-greek.txt",
            "Ο Παρθενω\u{301}νας στην Ακρο\u{301}πολη",
            &["Παρθενώνας", "Ακρόπολη"],
        ),
        (
            "decomposed-korean.txt",
            "\u{1112}\u{1161}\u{11AB}\u{1100}\u{116E}\u{11A8}\u{110B}\u{1165} \u{1109}\u{1165}\u{110B}\u{116E}\u{11AF}",
            &["한국어", "서울 한국어"],
        ),
        (
            "greek.txt",
            "Η Αθήνα είναι η πρωτεύουσα της Ελλάδας.",
            &["Αθήνα", "ΑΘΉΝΑ", "πρωτεύουσα", "ελλάδας", "πρωτ"],
        ),
        (
            "cyrillic.txt",
            "Москва является столицей Российской Федерации.",
            &["москва", "МОСКВА", "столицей", "Федерации", "столи"],
        ),
        (
            "devanagari.txt",
            "भारत की राजधानी नई दिल्ली है और हिन्दी भाषा बोली जाती है।",
            &["राजधानी", "दिल्ली", "हिन्दी भाषा", "राजधा"],
        ),
        (
            "chinese.txt",
            "北京是中华人民共和国的首都，也是政治中心。",
            &["北京", "人民共和国", "中华", "政治中心", "共和"],
        ),
        (
            "japanese.txt",
            "東京都は日本の首都であり、ひらがなとカタカナと漢字を使います。",
            &["東京", "京都", "ひらがな", "カタカナ", "漢字を使", "日本の首都"],
        ),
        (
            "thai.txt",
            "กรุงเทพมหานครเป็นเมืองหลวงของประเทศไทย",
            &["กรุงเทพ", "เมืองหลวง", "ประเทศไทย", "มหานคร"],
        ),
    ];
    for (name, text, _) in docs {
        x.doc(name, text);
    }
    for (name, _, queries) in docs {
        for q in *queries {
            assert_eq!(x.find(q), [*name], "{q:?} should find only {name}");
        }
    }
    // Japanese 京都 is inside 東京都: found as a substring, as Lucene's bigrams would.
    // And an absent word in each script finds nothing.
    for q in [
        "invoices",
        "résumés",
        "Σπάρτη",
        "Киев",
        "मुंबई",
        "上海",
        "大阪",
        "เชียงใหม่",
    ] {
        assert!(x.find(q).is_empty(), "{q:?} should find nothing");
    }
}

#[test]
fn queries_too_short_or_without_words_search_nothing() {
    let mut x = Index::new();
    x.doc("a.txt", "ab cd 東 x");
    for q in ["ab", "東", "", "   ", "***", "\"\"", "-- --"] {
        assert!(content::match_expr(q).is_none(), "{q:?}");
        assert!(x.find(q).is_empty(), "{q:?}");
    }
    // Two characters of a script without spaces are enough.
    x.doc("b.txt", "東京");
    assert_eq!(x.find("東京"), ["b.txt"]);
}

// ---- Words, phrases, prefixes ----

#[test]
fn two_words_far_apart_in_one_document_are_found() {
    let mut x = Index::new();
    let filler = "lorem ipsum dolor sit amet ".repeat(30_000); // about 800 KB
    x.doc("far.txt", &format!("aardvark {filler} zymurgy"));
    x.doc("one.txt", "aardvark only");
    x.doc("other.txt", "zymurgy only");
    assert_eq!(x.find("aardvark zymurgy"), ["far.txt"]);
    assert_eq!(x.find("zymurgy aardvark"), ["far.txt"]);
}

#[test]
fn a_word_with_inner_punctuation_is_a_phrase() {
    let mut x = Index::new();
    x.doc("phrase.txt", "a state of the art design");
    x.doc("scattered.txt", "the art of state design");
    assert_eq!(x.find("state-of-the-art"), ["phrase.txt"]);
    assert_eq!(
        sorted(x.find("state art design")),
        ["phrase.txt", "scattered.txt"]
    );
}

#[test]
fn the_last_word_is_a_prefix_from_three_characters() {
    let mut x = Index::new();
    x.doc("long.txt", "documentation for the project");
    x.doc("short.txt", "doc notes");
    assert_eq!(x.find("docu"), ["long.txt"]);
    assert_eq!(x.find("project docum"), ["long.txt"]);
    // Three characters: a prefix (the prefix index serves it).
    assert_eq!(sorted(x.find("doc")), ["long.txt", "short.txt"]);
    // Two: the whole word only.
    assert!(x.find("project do").is_empty());
    assert_eq!(x.find("doc no"), Vec::<String>::new());
    assert_eq!(x.find("notes doc"), ["short.txt"], "doc* matches doc");
    // Only the last word is a prefix.
    assert!(x.find("docum project").is_empty());
    // A prefix inside a phrase applies to its last part.
    x.doc("hyphen.txt", "a well-documented module");
    assert_eq!(x.find("well-docu"), ["hyphen.txt"]);
}

// ---- FTS5 syntax in a query is text ----

#[test]
fn query_syntax_is_searched_as_plain_text() {
    let mut x = Index::new();
    x.doc("words.txt", "near and or not text near column secret");
    x.doc("other.txt", "unrelated content here");
    for q in [
        "NEAR",
        "AND",
        "near AND",
        "\"near\"",
        "near*",
        "*near",
        "\"near and\"",
        "NOT secret",
        "secret OR near",
        "NEAR(and)",
        "text:near",
        "column:secret",
        "^near",
        "(near)",
        "-secret",
        "+secret",
        "\"secret near",
        "column : secret",
    ] {
        let hits = content::search_content(&x.s, &parse(q), 20, &|_| true, Budget::unlimited());
        let hits = hits.unwrap_or_else(|e| panic!("{q:?}: {e}"));
        assert_eq!(names(&hits.hits), ["words.txt"], "{q:?} as plain words");
    }
    // `OR` is a word, not an operator: both words must be there.
    assert!(x.find("secret OR unrelated").is_empty());
    // `*` alone or among words adds nothing and breaks nothing.
    assert_eq!(x.find("secret * near"), ["words.txt"]);
    assert!(x.find("* *").is_empty());
}

// ---- Filters ----

/// `ext:` is in the SQL: with more matches of another type than one read takes (and
/// newer, so read first), the PDF is still found, ranked or in rowid order.
#[test]
fn ext_filters_count_only_matching_files() {
    let mut x = Index::new();
    x.s.begin().unwrap();
    let pdf = x.doc("report.pdf", "needle in a pdf");
    x.doc("picture.png", "needle in an image's text");
    for i in 0..(CONTENT_ROWS as usize + 100) {
        x.doc(&format!("note{i}.txt"), "needle needle needle in text");
    }
    x.s.commit().unwrap();
    let ranked = x.find_with("needle ext:pdf", Budget::unlimited());
    assert!(ranked.ranked);
    assert_eq!(names(&ranked.hits), ["report.pdf"]);
    assert_eq!(ranked.hits[0].id, pdf);
    assert_eq!(ranked.hits[0].tier, content::CONTENT_TIER);
    // No time for the ranked read: rowid order, newest ids first, still found.
    let rowid = x.find_with(
        "needle ext:pdf",
        Budget::from_now(Duration::ZERO, Duration::from_secs(60)),
    );
    assert!(!rowid.ranked);
    assert_eq!(names(&rowid.hits), ["report.pdf"]);
    // type: too (text/plain is a document as well as text, as in Baloo).
    assert_eq!(x.find("needle type:image"), ["picture.png"]);
    let text = x.find("needle type:text");
    assert_eq!(text.len(), 20);
    assert!(text.iter().all(|n| n.ends_with(".txt")));
    // folder: gives no content results; file: changes nothing.
    assert!(x.find("needle folder:").is_empty());
    assert_eq!(x.find("needle file: ext:pdf"), ["report.pdf"]);
}

#[test]
fn in_filters_read_on_past_rejected_matches() {
    let mut x = Index::new();
    let keep = x.dir(x.root, "Keep");
    let other = x.dir(x.root, "Other");
    x.s.begin().unwrap();
    x.doc_in(keep, "kept.txt", "walrus facts");
    for i in 0..300 {
        x.doc_in(other, &format!("o{i}.txt"), "walrus walrus");
    }
    x.s.commit().unwrap();
    assert_eq!(x.find("walrus in:keep"), ["kept.txt"]);
    let rowid = x.find_with(
        "walrus in:keep",
        Budget::from_now(Duration::ZERO, Duration::from_secs(60)),
    );
    assert_eq!(names(&rowid.hits), ["kept.txt"]);
    assert!(x.find("walrus in:nowhere").is_empty());
    assert!(
        x.find("walrus in:kept").is_empty(),
        "the file's own name isn't a folder's"
    );
    // `keep` rejects like `in:`.
    let hits = content::search_content(
        &x.s,
        &parse("walrus"),
        20,
        &|p: &Path| p.ends_with("Keep/kept.txt"),
        Budget::unlimited(),
    )
    .unwrap();
    assert_eq!(names(&hits.hits), ["kept.txt"]);
}

/// A root's row has its whole path; `in:` goes by its last part, as in the names index.
#[test]
fn an_in_filter_takes_a_roots_name_not_its_path() {
    let mut x = Index::new();
    let root = x.s.upsert_root(Path::new("/srv/library"), x.g).unwrap();
    x.doc_in(root, "book.txt", "walrus facts");
    assert_eq!(x.find("walrus in:library"), ["book.txt"]);
    assert!(x.find("walrus in:srv").is_empty());
}

#[test]
fn ranked_results_put_the_better_match_first() {
    let mut x = Index::new();
    let filler = "other words entirely ".repeat(200);
    x.doc("weak.txt", &format!("pangolin {filler}"));
    x.doc("strong.txt", "pangolin pangolin pangolin scales");
    x.doc("middle.txt", &format!("pangolin pangolin {filler}"));
    let found = x.find_with("pangolin", Budget::unlimited());
    assert!(found.ranked);
    assert_eq!(names(&found.hits), ["strong.txt", "middle.txt", "weak.txt"]);
}

// ---- Reading: limits, order, plans ----

/// The ranked read gets no time, so matches come in rowid order until `until`.
fn rowid_only(until: Duration) -> Budget {
    Budget::from_now(Duration::ZERO, until)
}

#[test]
fn the_rowid_read_shows_the_texts_stored_last_first() {
    let mut x = Index::new();
    x.s.begin().unwrap();
    for i in 0..700 {
        x.doc(&format!("n{i}.txt"), "puffin colony");
    }
    // Stored again: now the last.
    let first = x.s.find(Path::new("/r/n0.txt")).unwrap().unwrap();
    let identity = x.s.text_identity(first).unwrap().unwrap();
    x.s.put_text(first, &identity, "text", 1, "puffin again").unwrap();
    x.s.commit().unwrap();
    let found = x.find_with("puffin", rowid_only(Duration::from_secs(60)));
    assert!(!found.ranked);
    assert_eq!(
        names(&found.hits)[..4],
        ["n0.txt", "n699.txt", "n698.txt", "n697.txt"]
    );
}

#[test]
fn a_search_reads_at_most_its_row_limit_and_stops_at_its_deadline() {
    let mut x = Index::new();
    x.s.begin().unwrap();
    for i in 0..(CONTENT_ROWS + 200) {
        x.doc(&format!("n{i}.txt"), "puffin colony");
    }
    x.s.commit().unwrap();
    // How many matches are read when every one is rejected.
    let read = |budget: Budget| {
        let calls = Cell::new(0);
        let reject = |_: &Path| {
            calls.set(calls.get() + 1);
            false
        };
        let found = content::search_content(&x.s, &parse("puffin"), 20, &reject, budget).unwrap();
        assert!(found.hits.is_empty());
        calls.get()
    };
    assert_eq!(read(Budget::unlimited()), CONTENT_ROWS);
    assert_eq!(read(rowid_only(Duration::from_secs(60))), CONTENT_ROWS);
    // No time for the rowid read either: it stops at SQLite's first look at the clock.
    let stopped = read(rowid_only(Duration::ZERO));
    assert!(stopped < CONTENT_ROWS / 2, "{stopped} read past the deadline");
}

/// `first.txt` ranks first; `deep.txt` lies so deep that finding its path takes SQLite
/// long enough to look at the clock.
fn first_and_deep() -> (Index, i64) {
    let mut x = Index::new();
    x.doc("first.txt", "gibbon gibbon gibbon");
    x.s.begin().unwrap();
    let mut parent = x.root;
    for _ in 0..400 {
        parent = x.dir(parent, "d");
    }
    let deep = x.doc_in(parent, "deep.txt", "one gibbon among other words here");
    x.s.commit().unwrap();
    (x, deep)
}

/// Searches with a ranked read whose time runs out just after its first match, when
/// `then` runs.
fn cut_short(s: &Store, query: &str, then: &dyn Fn()) -> content::Found {
    let start = Instant::now();
    let budget = Budget {
        ranked: start + Duration::from_millis(300),
        until: start + Duration::from_secs(60),
    };
    let first = Cell::new(true);
    let keep = |_: &Path| {
        if first.replace(false) {
            then();
            std::thread::sleep(budget.ranked.saturating_duration_since(Instant::now()));
        }
        true
    };
    content::search_content(s, &parse(query), 20, &keep, budget).unwrap()
}

#[test]
fn a_match_whose_path_ran_out_of_time_is_read_by_the_next_pass() {
    let (x, _) = first_and_deep();
    let found = cut_short(&x.s, "gibbon", &|| ());
    assert!(!found.ranked);
    assert_eq!(names(&found.hits), ["first.txt", "deep.txt"]);
}

#[test]
fn a_writer_committing_during_a_search_doesnt_change_what_it_sees() {
    let (mut x, deep) = first_and_deep();
    let late = x.doc("late.txt", "nothing yet");
    let identity = x.s.text_identity(late).unwrap().unwrap();
    let reader = Store::open_beside_writer(&x.t.path("index.sqlite")).unwrap();
    reader.attach_content_beside_writer(&x.content_path()).unwrap();
    // Between the two reads of one search: one text goes and one comes.
    let found = cut_short(&reader, "gibbon", &|| {
        x.s.begin().unwrap();
        x.s.delete_text(deep).unwrap();
        x.s.put_text(late, &identity, "text", 1, "a late gibbon").unwrap();
        x.s.commit().unwrap();
    });
    assert_eq!(names(&found.hits), ["first.txt", "deep.txt"]);
    let next = content::search_content(&reader, &parse("gibbon"), 20, &|_| true, Budget::unlimited());
    assert_eq!(names(&next.unwrap().hits), ["first.txt", "late.txt"]);
}

/// FTS5 gives the matches in order (nothing is sorted after it), and each costs two
/// lookups by row id, whatever the filters.
#[test]
fn matches_are_joined_to_their_entries_by_row_id() {
    let x = Index::new();
    for query in ["word", "word ext:pdf", "word type:image"] {
        for ranked in [true, false] {
            let plan = content::content_plan(&x.s, ranked, &parse(query).filters).unwrap();
            assert_eq!(plan.len(), 3, "{plan:?}");
            assert!(plan[0].starts_with("SCAN t VIRTUAL TABLE INDEX"), "{plan:?}");
            assert_eq!(plan[1], "SEARCH d USING INTEGER PRIMARY KEY (rowid=?)");
            assert_eq!(plan[2], "SEARCH e USING INTEGER PRIMARY KEY (rowid=?)");
        }
    }
}

// ---- Secure delete ----

#[test]
fn a_deleted_documents_words_leave_the_file_and_its_wal() {
    let mut x = Index::new();
    let word = b"quokkaxylophone";
    x.s.begin().unwrap();
    for i in 0..40 {
        x.doc(
            &format!("f{i}.txt"),
            &"plain filler words for the index ".repeat(50),
        );
    }
    let gone = x.doc("secret.txt", "the quokkaxylophone plan, a unique word");
    x.s.commit().unwrap();
    assert!(x.s.checkpoint().unwrap());
    let db = x.content_path();
    assert!(
        contains(&fs::read(&db).unwrap(), word),
        "the word is in the file first"
    );
    assert_eq!(x.find("quokkaxylophone"), ["secret.txt"]);

    x.s.begin().unwrap();
    assert!(x.s.delete_text(gone).unwrap());
    x.s.commit().unwrap();
    assert!(x.s.take_deleted(), "the writer is told a checkpoint is owed");
    // Before the checkpoint the WAL holds the change.
    assert!(fs::metadata(side(&db, "-wal")).unwrap().len() > 0);
    assert!(x.s.checkpoint().unwrap());
    let wal = fs::read(side(&db, "-wal")).unwrap_or_default();
    assert!(wal.is_empty(), "both checkpoints truncate their WAL");
    assert!(!contains(&fs::read(&db).unwrap(), word), "content.sqlite");
    assert!(!contains(&fs::read(x.t.path("index.sqlite")).unwrap(), word));
    assert!(x.find("quokkaxylophone").is_empty());
    assert_eq!(x.s.text_identity(gone).unwrap(), None);
    // Deleting again: nothing there.
    assert!(!x.s.delete_text(gone).unwrap());
}

#[test]
fn replacing_a_documents_text_removes_the_old_words() {
    let mut x = Index::new();
    let id = x.doc("draft.txt", "first version mentions flamingo");
    let identity = x.s.text_identity(id).unwrap().unwrap();
    x.s.put_text(id, &identity, "text", 1, "second version mentions heron")
        .unwrap();
    assert!(x.s.checkpoint().unwrap());
    assert!(x.find("flamingo").is_empty());
    assert_eq!(x.find("heron"), ["draft.txt"]);
    assert!(!contains(&fs::read(x.content_path()).unwrap(), b"flamingo"));
}

#[test]
fn long_text_is_cut_and_marked_partial() {
    let mut x = Index::new();
    let id = x.doc("short.txt", "short text");
    let identity = x.s.text_identity(id).unwrap().unwrap();
    let long = format!("{} tailword", "a".repeat(content::MAX_TEXT));
    let state = x.s.put_text(id, &identity, "text", 1, &long).unwrap();
    assert_eq!(state, content::DocState::Partial);
    assert!(x.find("tailword").is_empty());
    let state = x.s.put_text(id, &identity, "text", 1, " \u{7} ... ").unwrap();
    assert_eq!(state, content::DocState::Empty);
    assert_eq!(x.s.content_totals().unwrap(), (0, 0));
    assert_eq!(x.s.text_identity(id).unwrap(), Some(identity));
}

/// A write that fails halfway changes nothing, alone or in a batch, which goes on.
#[test]
fn a_text_is_stored_whole_or_not_at_all() {
    let mut x = Index::new();
    let id = x.doc("a.txt", "the old lynx");
    let identity = x.s.text_identity(id).unwrap().unwrap();
    raw(&x.content_path())
        .execute_batch(
            "CREATE TRIGGER fail BEFORE INSERT ON docs WHEN new.grp = 'bad'
             BEGIN SELECT RAISE(ABORT, 'fail'); END;
             CREATE TRIGGER fail_pending BEFORE DELETE ON pending
             BEGIN SELECT RAISE(ABORT, 'fail'); END;",
        )
        .unwrap();
    assert!(x.s.put_text(id, &identity, "bad", 1, "the new lynx").is_err());
    assert_eq!(x.find("old lynx"), ["a.txt"]);
    x.s.begin().unwrap();
    let other = x.doc("b.txt", "a lynx in the same batch");
    assert!(x.s.put_text(id, &identity, "bad", 1, "the new lynx").is_err());
    x.s.commit().unwrap();
    assert_eq!(sorted(x.find("lynx")), ["a.txt", "b.txt"]);
    assert_eq!(x.s.text_identity(id).unwrap(), Some(identity));
    // Deleting: its place in the queue can't be, so neither are its row and text.
    raw(&x.content_path())
        .execute("INSERT INTO pending VALUES (?1, 5)", [other])
        .unwrap();
    assert!(x.s.delete_text(other).is_err());
    assert_eq!(sorted(x.find("lynx")), ["a.txt", "b.txt"]);
    assert!(x.s.text_identity(other).unwrap().is_some());
}

#[test]
fn deleting_a_text_takes_its_file_off_the_queue() {
    let mut x = Index::new();
    let id = x.doc("a.txt", "a lynx");
    let c = raw(&x.content_path());
    c.execute("INSERT INTO pending VALUES (?1, 5), (?1 + 1, 5)", [id])
        .unwrap();
    x.s.delete_text(id).unwrap();
    assert_eq!(number(&c, "SELECT count(*) FROM pending"), 1);
    assert_eq!(number(&c, "SELECT id FROM pending"), id + 1);
    // Also a file that is only queued.
    assert!(!x.s.delete_text(id + 1).unwrap());
    assert_eq!(number(&c, "SELECT count(*) FROM pending"), 0);
}

/// Texts without a row and rows without a text (a crash, a bug) don't outlive the next
/// attach: the first would keep words nothing can find or delete, the second would keep
/// the file from being read again.
#[test]
fn attaching_deletes_texts_and_rows_left_without_each_other() {
    let mut x = Index::new();
    let word = b"quokkaxylophone";
    x.doc("kept.txt", "an okapi, kept");
    let empty = x.doc("empty.txt", " ... ");
    let no_row = x.doc("no-row.txt", "the quokkaxylophone text");
    let no_text = x.doc("no-text.txt", "an okapi, lost");
    x.s.detach_content().unwrap();
    let db = x.content_path();
    let text_id = |c: &rusqlite::Connection, entry: i64| {
        number(c, &format!("SELECT id FROM docs WHERE entry = {entry}"))
    };
    {
        let c = raw(&db);
        let id = text_id(&c, no_text);
        c.execute(
            "INSERT INTO texts(texts, rowid, text) VALUES ('delete', ?1, 'an okapi, lost')",
            [id],
        )
        .unwrap();
        c.execute("DELETE FROM bodies WHERE id = ?1", [id]).unwrap();
        c.execute("DELETE FROM docs WHERE entry = ?1", [no_row]).unwrap();
    }
    assert!(contains(&fs::read(&db).unwrap(), word));
    x.s.take_deleted();
    x.s.attach_content(&db).unwrap();
    assert!(x.s.take_deleted(), "a checkpoint is owed");
    assert!(x.s.checkpoint().unwrap());
    assert!(!contains(&fs::read(&db).unwrap(), word));
    assert_eq!(x.s.text_identity(no_text).unwrap(), None);
    // An empty document has a row and no text: that is how it should be.
    assert!(x.s.text_identity(empty).unwrap().is_some());
    assert_eq!(x.find("okapi"), ["kept.txt"]);
    let c = raw(&db);
    assert_eq!(number(&c, "SELECT count(*) FROM bodies"), 1);
    assert_eq!(number(&c, "SELECT count(*) FROM texts_docsize"), 1);
    assert_eq!(number(&c, "SELECT count(*) FROM docs"), 2);
}

/// After deletes the file keeps its size; `release_free_pages` shortens it a bounded
/// step at a time, with secure delete on and through the WAL.
#[test]
fn freed_pages_are_given_back_in_bounded_steps() {
    let mut x = Index::new();
    let word = b"quokkaxylophone";
    x.s.begin().unwrap();
    let ids: Vec<i64> = (0..100)
        .map(|i| {
            let text = format!("{} quokkaxylophone{i} ", "bittern reeds ".repeat(2000));
            x.doc(&format!("f{i}.txt"), &text)
        })
        .collect();
    // Last in the file, so its pages must move into the freed ones.
    x.doc("last.txt", &format!("{} kestrel", "wing ".repeat(5000)));
    for id in ids {
        x.s.delete_text(id).unwrap();
    }
    x.s.commit().unwrap();
    assert!(x.s.checkpoint().unwrap());
    let db = x.content_path();
    let before = fs::metadata(&db).unwrap().len();
    let free = x.s.release_free_pages(0).unwrap();
    assert!(free > 400, "{free}");
    let mut left = x.s.release_free_pages(50).unwrap();
    assert_eq!(left, free - 50, "one step frees what it was asked to");
    let mut steps = 1;
    while left > 0 {
        left = x.s.release_free_pages(50).unwrap();
        steps += 1;
    }
    assert!(steps >= free / 50, "{steps}");
    assert!(x.s.checkpoint().unwrap());
    let after = fs::metadata(&db).unwrap().len();
    // What is left is mostly FTS5's own index, whose pages empty only partly.
    assert!(after < before / 3, "{after} of {before}");
    let bytes = fs::read(&db).unwrap();
    assert!(!contains(&bytes, word) && !contains(&bytes, b"bittern"));
    assert_eq!(x.find("kestrel"), ["last.txt"]);
    let c = raw(&db);
    let ok: String = c.query_row("PRAGMA integrity_check", [], |r| r.get(0)).unwrap();
    assert_eq!(ok, "ok");
    c.execute("INSERT INTO texts(texts) VALUES ('integrity-check')", [])
        .unwrap();
}

// ---- Application ids ----

#[test]
fn delete_index_refuses_the_other_index() {
    let t = TempDir::new();
    let names_db = t.path("index.sqlite");
    let content_db = t.path("content.sqlite");
    let s = Store::open(&names_db).unwrap();
    s.attach_content(&content_db).unwrap();
    s.detach_content().unwrap();

    // A names index (VSR1) where the content index belongs, and the reverse.
    let swapped_names = t.path("swapped-names.sqlite");
    let swapped_content = t.path("swapped-content.sqlite");
    fs::copy(&names_db, &swapped_names).unwrap();
    fs::copy(&content_db, &swapped_content).unwrap();
    assert!(matches!(
        store::delete_index(&swapped_names, content::APPLICATION_ID),
        Err(Error::NotAnIndex)
    ));
    assert!(matches!(s.delete_content(&swapped_names), Err(Error::NotAnIndex)));
    assert!(matches!(s.attach_content(&swapped_names), Err(Error::NotAnIndex)));
    assert!(!s.has_content());
    assert!(matches!(
        store::delete_index(&swapped_content, store::APPLICATION_ID),
        Err(Error::NotAnIndex)
    ));
    assert!(matches!(Store::open(&swapped_content), Err(Error::NotAnIndex)));
    assert!(matches!(
        Store::open_read(&swapped_content),
        Err(Error::NotAnIndex)
    ));
    assert!(
        swapped_names.exists() && swapped_content.exists(),
        "both left alone"
    );

    // Each id deletes its own index, side files too.
    fs::write(side(&swapped_content, "-wal"), b"").unwrap();
    store::delete_index(&swapped_content, content::APPLICATION_ID).unwrap();
    assert!(!swapped_content.exists() && !side(&swapped_content, "-wal").exists());
    store::delete_index(&swapped_names, store::APPLICATION_ID).unwrap();
    assert!(!swapped_names.exists());

    // Turning content off deletes content.sqlite only.
    s.attach_content(&content_db).unwrap();
    s.delete_content(&content_db).unwrap();
    assert!(!s.has_content());
    assert!(!content_db.exists());
    for suffix in store::SIDE_FILES {
        assert!(!side(&content_db, suffix).exists(), "{suffix}");
    }
    assert!(names_db.exists());
    assert!(s.checkpoint().unwrap(), "main alone checkpoints after the detach");
}

#[test]
fn attach_refuses_other_files_and_rebuilds_an_old_schema() {
    let t = TempDir::new();
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    let doc = t.path("doc.sqlite");
    fs::write(&doc, b"not a database, a user's document").unwrap();
    assert!(matches!(s.attach_content(&doc), Err(Error::NotAnIndex)));
    let empty = t.path("empty.sqlite");
    fs::write(&empty, b"").unwrap();
    assert!(matches!(s.attach_content(&empty), Err(Error::NotAnIndex)));
    assert_eq!(fs::read(&doc).unwrap(), b"not a database, a user's document");

    // Another schema version: deleted and made again, empty.
    let db = t.path("content.sqlite");
    s.attach_content(&db).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    let id = s
        .put(
            root,
            b"a.txt",
            &Stat {
                dev: 1,
                is_dir: false,
                size: 1,
                mtime: 1,
                ino: 9,
            },
            g,
        )
        .unwrap()
        .id;
    s.put_text(id, &Identity::default(), "text", 1, "kiwifruit")
        .unwrap();
    s.detach_content().unwrap();
    {
        let c = rusqlite::Connection::open(&db).unwrap();
        c.execute("UPDATE meta SET value = 999 WHERE key = 'schema'", [])
            .unwrap();
    }
    s.attach_content(&db).unwrap();
    assert!(s.content_current().unwrap());
    assert_eq!(s.content_totals().unwrap(), (0, 0));
    // The prefix index the measurement chose is made.
    {
        let c = rusqlite::Connection::open(&db).unwrap();
        let sql: String = c
            .query_row("SELECT sql FROM sqlite_master WHERE name = 'texts'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(sql.contains("prefix='3'"), "{sql}");
    }
    // The file is 0600 and the content index is VSC1 in its header.
    let head = fs::read(&db).unwrap();
    assert_eq!(&head[68..72], b"VSC1");
    assert_eq!(fs::metadata(&db).unwrap().permissions().mode() & 0o777, 0o600);
}

/// SQLite deletes a `-journal` it can't read, and writes over the others.
#[test]
fn attaching_leaves_a_users_file_under_a_side_files_name() {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut x = Index::new();
        x.doc("a.txt", "an okapi");
        x.s.detach_content().unwrap();
        let db = x.content_path();
        let mine = side(&db, suffix);
        fs::write(&mine, b"my own notes").unwrap();
        let before = fs::read(&db).unwrap();
        assert!(matches!(x.s.attach_content(&db), Err(Error::NotAnIndex)));
        assert_eq!(fs::read(&mine).unwrap(), b"my own notes", "{suffix}");
        assert_eq!(fs::read(&db).unwrap(), before);
        fs::remove_file(&mine).unwrap();
        x.s.attach_content(&db).unwrap();
        assert_eq!(x.find("okapi"), ["a.txt"]);
    }
}

#[test]
fn attaching_checks_the_folder_and_makes_the_file_private() {
    let t = TempDir::new();
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    let mode = |p: &Path, mode| fs::set_permissions(p, fs::Permissions::from_mode(mode)).unwrap();
    let dir = t.path("shared");
    fs::create_dir(&dir).unwrap();
    let db = dir.join("content.sqlite");
    for (bits, allowed) in [(0o777, false), (0o770, false), (0o755, true)] {
        mode(&dir, bits);
        match s.attach_content(&db) {
            Ok(()) => assert!(allowed, "{bits:o}"),
            Err(e) => assert!(!allowed && matches!(e, Error::UnsafeFolder), "{bits:o}: {e}"),
        }
        assert_eq!((s.has_content(), db.exists()), (allowed, allowed), "{bits:o}");
    }
    // One that others could read is made private again.
    s.detach_content().unwrap();
    mode(&db, 0o644);
    s.attach_content(&db).unwrap();
    assert_eq!(fs::metadata(&db).unwrap().permissions().mode() & 0o777, 0o600);
}

#[test]
fn deleting_through_a_link_deletes_the_index_it_points_to() {
    let t = TempDir::new();
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    let dir = t.path("real");
    fs::create_dir(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let db = dir.join("content.sqlite");
    let link = t.path("content.sqlite");
    symlink(&db, &link).unwrap();
    s.attach_content(&db).unwrap();
    s.delete_content(&link).unwrap();
    assert!(fs::read_dir(&dir).unwrap().next().is_none(), "side files too");
    assert_eq!(fs::read_link(&link).unwrap(), db, "the link stays");
    // Again, now that it points to nothing.
    s.delete_content(&link).unwrap();
}

#[test]
fn a_damaged_content_index_is_reported_or_made_again() {
    let mut x = Index::new();
    let db = x.content_path();
    let id = x.doc("a.txt", "a wombat burrow");
    let identity = x.s.text_identity(id).unwrap().unwrap();
    x.s.detach_content().unwrap();
    // Everything after the header: seen when attaching, which makes a new, empty index.
    let mut bytes = fs::read(&db).unwrap();
    bytes[100..].fill(0xA5);
    fs::write(&db, &bytes).unwrap();
    x.s.attach_content(&db).unwrap();
    assert!(x.s.content_current().unwrap());
    assert_eq!(x.s.content_totals().unwrap(), (0, 0));
    x.s.put_text(id, &identity, "text", 1, "a wombat burrow").unwrap();
    assert_eq!(x.find("wombat"), ["a.txt"]);

    // Only FTS5's index: not seen when attaching, but a search says so (it doesn't pass
    // for running out of time), and deleting and attaching mends it.
    x.s.detach_content().unwrap();
    {
        let c = raw(&db);
        // macOS's SQLite protects FTS5's own tables unless told otherwise.
        c.set_db_config(rusqlite::config::DbConfig::SQLITE_DBCONFIG_DEFENSIVE, false)
            .unwrap();
        let n = c.execute("UPDATE texts_data SET block = x'00FFFFFF' WHERE id > 10", []);
        assert!(n.unwrap() > 0);
    }
    x.s.attach_content(&db).unwrap();
    let found = content::search_content(&x.s, &parse("wombat"), 20, &|_| true, Budget::unlimited());
    assert!(found.is_err_and(|e| e.needs_rebuild()));
    x.s.delete_content(&db).unwrap();
    x.s.attach_content(&db).unwrap();
    assert!(x.find("wombat").is_empty());
}

// ---- Readers ----

#[test]
fn a_reader_beside_the_writer_searches_and_never_creates() {
    let mut x = Index::new();
    let id = x.doc("a.txt", "capybara meadow");
    let identity = x.s.text_identity(id).unwrap().unwrap();
    let reader = Store::open_beside_writer(&x.t.path("index.sqlite")).unwrap();
    assert!(
        reader
            .attach_content_beside_writer(&x.t.path("missing.sqlite"))
            .is_err()
    );
    assert!(!x.t.path("missing.sqlite").exists());
    assert!(!reader.has_content());
    reader.attach_content_beside_writer(&x.content_path()).unwrap();
    let found =
        content::search_content(&reader, &parse("capybara"), 20, &|_| true, Budget::unlimited()).unwrap();
    assert_eq!(names(&found.hits), ["a.txt"]);
    // Read-only: writes fail.
    assert!(reader.put_text(id, &identity, "text", 1, "x").is_err());
}

#[test]
fn a_reader_refuses_another_database_and_another_schema() {
    let t = TempDir::new();
    let names_db = t.path("index.sqlite");
    let db = t.path("content.sqlite");
    let s = Store::open(&names_db).unwrap();
    s.attach_content(&db).unwrap();
    s.detach_content().unwrap();
    let reader = Store::open_beside_writer(&names_db).unwrap();
    raw(&db).execute_batch("PRAGMA application_id = 1").unwrap();
    assert!(matches!(
        reader.attach_content_beside_writer(&db),
        Err(Error::NotAnIndex)
    ));
    assert!(!reader.has_content());
    raw(&db)
        .execute_batch(&format!(
            "PRAGMA application_id = {}; UPDATE meta SET value = 999 WHERE key = 'schema'",
            content::APPLICATION_ID
        ))
        .unwrap();
    assert!(matches!(
        reader.attach_content_beside_writer(&db),
        Err(Error::OldSchema)
    ));
    assert!(!reader.has_content());
}

// ---- Texts whose file changed or went ----

/// What a store still holds of a word: found by a search, in the texts, in the index's words,
/// in the files.
fn holds(x: &Index, word: &str) -> (usize, i64, i64, bool) {
    let c = raw(&x.content_path());
    c.execute_batch("CREATE VIRTUAL TABLE temp.words USING fts5vocab(main, texts, row)")
        .unwrap();
    let count = |sql: &str| c.query_row(sql, [word], |r| r.get::<_, i64>(0)).unwrap();
    let files = ["content.sqlite", "content.sqlite-wal"]
        .iter()
        .any(|f| contains(&fs::read(x.t.path(f)).unwrap_or_default(), word.as_bytes()));
    (
        x.find(word).len(),
        count("SELECT count(*) FROM bodies WHERE instr(text, ?1) > 0"),
        count("SELECT count(*) FROM temp.words WHERE term = ?1"),
        files,
    )
}

fn pending(x: &Index) -> Vec<i64> {
    raw(&x.content_path())
        .prepare("SELECT id FROM pending ORDER BY id")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect()
}

const GONE: (usize, i64, i64, bool) = (0, 0, 0, false);

#[test]
fn a_changed_or_deleted_files_text_goes_with_its_row() {
    let mut x = Index::new();
    let folder = x.dir(x.root, "private");
    let kept = x.doc("kept.txt", "an okapi");
    let changed = x.doc_in(folder, "plan.txt", "quokkaxylophone");
    x.doc_in(folder, "deeper.txt", "narwhaltrombone");
    assert_eq!(holds(&x, "quokkaxylophone"), (1, 1, 1, true));
    let row = x.s.row(changed).unwrap().unwrap();
    let st = |ino: u64, size: i64, mtime: i64| Stat {
        dev: 1,
        is_dir: false,
        size,
        mtime,
        ino,
    };
    x.s.checkpoint().unwrap();
    x.s.take_deleted();

    // Seen again as it was, or on a disk with another number: the text stays.
    let same = st(row.ino, 15, 1000 + row.ino as i64);
    x.s.put(folder, b"plan.txt", &Stat { dev: 9, ..same }, x.g)
        .unwrap();
    assert!(!x.s.take_deleted());
    assert_eq!(x.find("quokkaxylophone"), ["plan.txt"]);

    // Another file at the same name keeps the row's id, not the text.
    let put = x.s.put(folder, b"plan.txt", &st(900, 15, 5000), x.g).unwrap();
    assert_eq!(put.id, changed);
    x.s.settle_noted().unwrap();
    assert!(x.find("quokkaxylophone").is_empty(), "at once");
    assert_eq!(x.s.text_identity(changed).unwrap(), None);
    assert_eq!(pending(&x), [changed], "to be read again");
    assert!(x.s.take_deleted(), "a checkpoint is owed");
    assert!(x.s.checkpoint().unwrap());
    assert!(!x.s.take_deleted());
    assert_eq!(holds(&x, "quokkaxylophone"), GONE);

    // Its new text.
    x.s.put(folder, b"plan.txt", &st(900, 15, 6000), x.g).unwrap();
    let identity = Identity {
        dev: 1,
        ino: 900,
        size: 15,
        mtime_ns: 6000 * 1_000_000_000 + 7,
        ctime_ns: 0,
    };
    x.s.put_text(changed, &identity, "text", 1, "tapirbassoonist")
        .unwrap();
    assert_eq!(x.find("tapirbassoonist"), ["plan.txt"]);

    // The folder is excluded or deleted: everything below it goes.
    x.s.delete_subtree(folder).unwrap();
    x.s.settle_noted().unwrap();
    assert!(x.find("narwhaltrombone").is_empty() && x.find("tapirbassoonist").is_empty());
    assert_eq!(pending(&x), Vec::<i64>::new());
    assert!(x.s.checkpoint().unwrap());
    for word in ["narwhaltrombone", "tapirbassoonist"] {
        assert_eq!(holds(&x, word), GONE, "{word}");
    }
    assert_eq!(x.find("okapi"), ["kept.txt"]);
    assert!(x.s.text_identity(kept).unwrap().is_some());

    // With the content index detached, names change as before.
    x.s.detach_content().unwrap();
    x.s.delete_subtree(kept).unwrap();
}

/// The inode number, the size or the time alone says that a file is another or was changed: one
/// put in its place with its time kept, an edit that keeps the size, one within the second.
#[test]
fn any_one_change_of_a_file_takes_its_text() {
    let changes: [(&str, u64, i64, i64); 3] = [("inode", 1, 0, 0), ("size", 0, 1, 0), ("time", 0, 0, 1)];
    for (what, ino, size, mtime) in changes {
        let mut x = Index::new();
        let id = x.doc("plan.txt", "quokkaxylophone");
        let old = x.s.text_identity(id).unwrap().unwrap();
        let st = Stat {
            dev: 1,
            is_dir: false,
            // Not the number of another file here.
            ino: old.ino + ino * 1000,
            size: old.size + size,
            mtime: old.mtime_ns.div_euclid(1_000_000_000) + mtime,
        };
        assert_eq!(x.s.put(x.root, b"plan.txt", &st, x.g).unwrap().id, id);
        x.s.settle_noted().unwrap();
        assert!(x.find("quokkaxylophone").is_empty(), "{what}");
        assert_eq!(pending(&x), [id], "{what}");
        assert!(x.s.checkpoint().unwrap());
        assert_eq!(holds(&x, "quokkaxylophone"), GONE, "{what}");
    }
}

/// An edit is reported under one of a file's names: the text goes under all of them.
#[test]
fn an_edit_takes_the_text_from_every_hard_link() {
    let mut x = Index::new();
    let one = x.doc("one.txt", "quokkaxylophone");
    let other = x.doc("other.txt", "an okapi");
    let identity = x.s.text_identity(one).unwrap().unwrap();
    let mut st = Stat {
        dev: 1,
        is_dir: false,
        ino: identity.ino,
        size: identity.size,
        mtime: identity.mtime_ns.div_euclid(1_000_000_000),
    };
    let two = x.s.put(x.root, b"two.txt", &st, x.g).unwrap().id;
    x.s.put_text(two, &identity, "text", 1, "quokkaxylophone")
        .unwrap();
    assert_eq!(sorted(x.find("quokkaxylophone")), ["one.txt", "two.txt"]);
    st.mtime += 1;
    x.s.put(x.root, b"one.txt", &st, x.g).unwrap();
    x.s.settle_noted().unwrap();
    assert!(x.find("quokkaxylophone").is_empty());
    assert_eq!(sorted_ids(pending(&x)), sorted_ids(vec![one, two]));
    assert!(x.s.text_identity(other).unwrap().is_some());
}

fn sorted_ids(mut v: Vec<i64>) -> Vec<i64> {
    v.sort();
    v
}

/// Between reading a file and storing its text the file can change or go, and the names index
/// can know of it already or not yet: what is on disk decides.
#[test]
fn a_text_read_before_its_file_changed_isnt_stored() {
    let t = TempDir::new();
    let home = t.dir("home");
    let file = home.join("plan.txt");
    fs::write(&file, "old words").unwrap();
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    common::crawl_root(&s, &home);
    s.attach_content(&t.path("content.sqlite")).unwrap();
    let id = s.find(&file).unwrap().unwrap();
    let folder = s.find(&home).unwrap().unwrap();
    let g = s.generation().unwrap();
    let found = |q: &str| {
        content::search_content(&s, &parse(q), 20, &|_| true, Budget::unlimited())
            .unwrap()
            .hits
            .len()
    };
    let queued = || number(&raw(&t.path("content.sqlite")), "SELECT count(*) FROM pending");
    let update = || {
        let now = Identity::of(&file).unwrap();
        let st = Stat {
            dev: now.dev,
            is_dir: false,
            ino: now.ino,
            size: now.size,
            mtime: now.mtime_ns.div_euclid(1_000_000_000),
        };
        assert_eq!(s.put(folder, b"plan.txt", &st, g).unwrap().id, id);
        s.settle_noted().unwrap();
    };
    let old = Identity::of(&file).unwrap();
    assert_eq!(
        s.put_text(id, &old, "text", 1, "old words").unwrap(),
        DocState::Ok
    );

    // The names index knows of the change, the text is what was read before it.
    fs::write(&file, "new and longer words").unwrap();
    update();
    assert_eq!(queued(), 1);
    raw(&t.path("content.sqlite"))
        .execute("DELETE FROM pending", [])
        .unwrap();
    assert_eq!(
        s.put_text(id, &old, "text", 1, "old words").unwrap(),
        DocState::Stale
    );
    assert_eq!((found("old"), queued()), (0, 1), "read again");

    // The text is newer than what the names index knows: stored, and it stays when that catches up.
    fs::write(&file, "the newest words of all").unwrap();
    let new = Identity::of(&file).unwrap();
    let state = s
        .put_text(id, &new, "text", 1, "the newest words of all")
        .unwrap();
    assert_eq!((state, found("newest")), (DocState::Ok, 1));
    update();
    assert_eq!(found("newest"), 1);

    // Changed again, and the names index doesn't know: neither it nor the text is right.
    raw(&t.path("content.sqlite"))
        .execute("DELETE FROM pending", [])
        .unwrap();
    fs::write(&file, "words that came after").unwrap();
    let state = s.put_text(id, &old, "text", 1, "old words").unwrap();
    assert_eq!((state, found("old"), queued()), (DocState::Stale, 0, 1));

    // Gone: nothing to read again.
    s.delete_subtree(id).unwrap();
    s.settle_noted().unwrap();
    assert_eq!(
        s.put_text(id, &new, "text", 1, "the newest").unwrap(),
        DocState::Stale
    );
    assert_eq!((found("newest"), queued()), (0, 0));
}

/// What the names index can't tell of a file that changed while it was read: an edit through
/// another hard link, and one within the same second that keeps the size.
#[test]
fn a_change_the_names_index_doesnt_know_keeps_a_text_out() {
    for linked in [true, false] {
        let t = TempDir::new();
        let home = t.dir("home");
        let (file, link) = (home.join("read.txt"), home.join("link.txt"));
        let write = |path: &Path, text: &str, ns: u32| {
            // In place: the same inode.
            fs::write(path, text).unwrap();
            let f = fs::OpenOptions::new().write(true).open(path).unwrap();
            f.set_modified(std::time::UNIX_EPOCH + Duration::new(1_700_000_000, ns))
                .unwrap();
        };
        write(&file, "old words", 100);
        fs::hard_link(&file, &link).unwrap();
        let s = Store::open(&t.path("index.sqlite")).unwrap();
        common::crawl_root(&s, &home);
        s.attach_content(&t.path("content.sqlite")).unwrap();
        let id = s.find(&file).unwrap().unwrap();
        let read = Identity::of(&file).unwrap();
        if linked {
            write(&link, "new and longer words", 100);
            let now = Identity::of(&link).unwrap();
            let st = Stat {
                dev: now.dev,
                is_dir: false,
                ino: now.ino,
                size: now.size,
                mtime: 1_700_000_000,
            };
            let folder = s.find(&home).unwrap().unwrap();
            s.put(folder, b"link.txt", &st, s.generation().unwrap()).unwrap();
        } else {
            write(&file, "new words", 200);
        }
        let state = s.put_text(id, &read, "text", 1, "old words").unwrap();
        assert_eq!(state, DocState::Stale, "linked: {linked}");
        assert_eq!(s.text_identity(id).unwrap(), None);
        let c = raw(&t.path("content.sqlite"));
        assert_eq!(number(&c, "SELECT id FROM pending"), id, "read again");
        let now = Identity::of(&file).unwrap();
        assert_eq!(
            s.put_text(id, &now, "text", 1, "new words").unwrap(),
            DocState::Ok
        );
    }
}

/// A folder gets no text. A file that can't be seen, with a row that doesn't know its inode
/// number, does.
#[test]
fn a_folder_gets_no_text_and_an_unknown_inode_is_no_change() {
    let mut x = Index::new();
    let identity = Identity {
        ino: 7,
        size: 5,
        ..Identity::default()
    };
    let folder = x.dir(x.root, "folder");
    let state = x.s.put_text(folder, &identity, "text", 1, "an okapi").unwrap();
    assert_eq!((state, pending(&x)), (DocState::Stale, vec![]));
    let st = Stat {
        dev: 1,
        is_dir: false,
        size: 9,
        mtime: 1000,
        ino: 0,
    };
    let id = x.s.put(x.root, b"plan.txt", &st, x.g).unwrap().id;
    let state = x.s.put_text(id, &identity, "text", 1, "an okapi").unwrap();
    assert_eq!(state, DocState::Ok);
    assert_eq!(x.find("okapi"), ["plan.txt"]);
    // One whose row says another size than was read is no longer that file.
    let id = x.doc("other.txt", "a tapir");
    let mut identity = x.s.text_identity(id).unwrap().unwrap();
    identity.size += 1;
    let state = x.s.put_text(id, &identity, "text", 1, "a wombat").unwrap();
    assert_eq!((state, pending(&x)), (DocState::Stale, vec![id]));
}

/// A search that is just ending doesn't keep deleted names on the disk until the next try.
#[test]
fn a_checkpoint_waits_a_moment_for_a_reader() {
    let mut x = Index::new();
    // A busy machine may wake the reader too late now and then, not every time.
    let done = (0..5).any(|i| {
        x.doc(&format!("{i}.txt"), "an okapi");
        let reader = raw(&x.t.path("index.sqlite"));
        reader
            .execute_batch("BEGIN; SELECT count(*) FROM entries;")
            .unwrap();
        x.doc(&format!("later{i}.txt"), "an okapi");
        let reading = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(40));
            drop(reader);
        });
        let done = x.s.checkpoint().unwrap();
        reading.join().unwrap();
        done
    });
    assert!(done);
}

/// Taking many texts out takes long: `checkpoint` does a little per call, and the names
/// deleted with them leave their file in the first.
#[test]
fn a_checkpoint_deletes_a_bounded_amount_of_text() {
    let mut x = Index::new();
    let folder = x.dir(x.root, "private");
    x.s.begin().unwrap();
    let text = "quokka words to fill it ".repeat(700);
    for i in 0..40 {
        x.doc_in(folder, &format!("walrusname{i}.txt"), &text);
    }
    // More than a call's share alone: it goes too.
    x.doc_in(folder, "long.txt", &text.repeat(10));
    x.doc("kept.txt", "an okapi");
    x.s.commit().unwrap();
    assert!(x.s.checkpoint().unwrap());
    assert!(!x.s.owes_texts());
    x.s.delete_subtree(folder).unwrap();
    x.s.settle_noted().unwrap();
    assert!(x.find("quokka").is_empty(), "not found from the first moment");
    let left = || number(&raw(&x.content_path()), "SELECT count(*) FROM docs");
    let mut before = left();
    assert_eq!(before, 42);
    let mut calls = 0;
    while !x.s.checkpoint().unwrap() {
        calls += 1;
        let now = left();
        assert!(now < before, "each call gets on");
        assert!(before - now <= 4, "{} texts of 17 kB in one call", before - now);
        before = now;
        if calls == 1 {
            assert!(x.s.owes_texts());
            assert_eq!(fs::metadata(x.t.path("index.sqlite-wal")).unwrap().len(), 0);
        }
    }
    assert!(calls >= 10, "{calls} calls");
    assert!(!x.s.owes_texts());
    assert_eq!(holds(&x, "quokka"), GONE);
    assert_eq!(x.find("okapi"), ["kept.txt"]);
}

/// SQLite detaches nothing inside a transaction: then the index stays attached, and texts
/// still go with their files.
#[test]
fn a_detach_that_fails_changes_nothing() {
    let mut x = Index::new();
    let id = x.doc("plan.txt", "quokkaxylophone");
    x.s.begin().unwrap();
    let text = x.s.text_identity(id).unwrap();
    assert!(text.is_some() && x.s.detach_content().is_err());
    x.s.commit().unwrap();
    assert!(x.s.has_content());
    x.s.delete_subtree(id).unwrap();
    assert!(x.s.checkpoint().unwrap());
    assert_eq!(holds(&x, "quokkaxylophone"), GONE);
    x.s.detach_content().unwrap();
    assert!(!x.s.has_content());
}

/// The names index's changes were kept and the content index's weren't (a crash between the
/// two commits): put right when it is attached.
#[test]
fn attaching_deletes_the_texts_of_files_changed_or_gone() {
    let mut x = Index::new();
    x.doc("kept.txt", "an okapi");
    let changed = x.doc("changed.txt", "quokkaxylophone");
    let gone = x.doc("gone.txt", "narwhaltrombone");
    raw(&x.content_path())
        .execute("INSERT INTO pending VALUES (?1, 1)", [gone])
        .unwrap();
    x.s.detach_content().unwrap();
    let c = raw(&x.t.path("index.sqlite"));
    c.execute("UPDATE entries SET size = 99 WHERE id = ?1", [changed])
        .unwrap();
    c.execute("DELETE FROM entries WHERE id = ?1", [gone]).unwrap();
    x.s.attach_content(&x.content_path()).unwrap();
    assert!(x.s.checkpoint().unwrap());
    assert_eq!(holds(&x, "quokkaxylophone"), GONE);
    assert_eq!(holds(&x, "narwhaltrombone"), GONE);
    assert_eq!(pending(&x), [changed]);
    assert_eq!(x.find("okapi"), ["kept.txt"]);
}

/// The same through the engine: a save over a file, then an exclusion of its folder.
#[test]
fn a_save_and_an_exclusion_leave_no_old_text() {
    use common::{FakeNotify, changed, drain};
    use vesper_search::live::{Engine, Never};
    use vesper_search::policy::Policy;
    let t = TempDir::new();
    let file = t.file("home/private/plan.txt");
    fs::write(&file, "quokkaxylophone").unwrap();
    let home = t.path("home");
    let mut policy = Policy::default_for(&home, b"");
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    s.attach_content(&t.path("content.sqlite")).unwrap();
    let mut e = Engine::start(s, &policy, FakeNotify::default(), b"", &[]).unwrap();
    drain(&mut e, &Never);
    let id = e.store.find(&file).unwrap().unwrap();
    let read = |e: &Engine<FakeNotify>, text: &str| {
        let now = Identity::of(&file).unwrap();
        e.store.put_text(id, &now, "text", 1, text).unwrap();
    };
    let find = |e: &Engine<FakeNotify>, q: &str| {
        content::search_content(&e.store, &parse(q), 20, &|_| true, Budget::unlimited())
            .unwrap()
            .hits
            .len()
    };
    let bytes = |word: &str| {
        ["content.sqlite", "content.sqlite-wal"]
            .iter()
            .any(|f| contains(&fs::read(t.path(f)).unwrap_or_default(), word.as_bytes()))
    };
    read(&e, "quokkaxylophone");
    assert_eq!(find(&e, "quokkaxylophone"), 1);
    let new = t.file("home/private/.plan.txt.new");
    fs::write(&new, "narwhaltrombone, longer").unwrap();
    fs::rename(&new, &file).unwrap();
    let folder = e.store.find(&t.path("home/private")).unwrap().unwrap();
    e.queue(vec![changed(folder, b"plan.txt")]);
    e.apply().unwrap();
    assert_eq!(e.store.find(&file).unwrap(), Some(id), "the row stays");
    assert_eq!(find(&e, "quokkaxylophone"), 0);
    assert!(!e.needs_checkpoint && !bytes("quokkaxylophone"));

    read(&e, "narwhaltrombone, longer");
    assert_eq!(find(&e, "narwhaltrombone"), 1);
    policy.excludes.push(t.path("home/private"));
    e.set_policy(&policy, b"").unwrap();
    assert_eq!(find(&e, "narwhaltrombone"), 0);
    e.flush_deleted().unwrap();
    assert!(!e.needs_checkpoint && !bytes("narwhaltrombone"));
}

/// Finding the folders of `in:` is part of the time budget: with none left, a search takes
/// far less than listing them does.
#[test]
fn an_in_filter_stops_at_the_deadline_too() {
    let mut x = Index::new();
    x.s.begin().unwrap();
    for i in 0..20_000 {
        x.dir(x.root, &format!("a{i}"));
    }
    x.doc("text.txt", "an okapi");
    x.s.commit().unwrap();
    let fastest = |f: &dyn Fn()| {
        (0..5)
            .map(|_| {
                let start = Instant::now();
                f();
                start.elapsed()
            })
            .min()
            .unwrap()
    };
    let listing = fastest(&|| assert_eq!(x.s.folders_named("a").unwrap().len(), 20_000));
    let search = fastest(&|| {
        x.find_with("okapi in:a", rowid_only(Duration::ZERO));
    });
    assert!(
        search < listing / 4,
        "{search:?} with no time, listing {listing:?}"
    );
}

#[test]
fn capitals_the_tokenizer_doesnt_know_are_found() {
    let mut x = Index::new();
    // Georgian and Cherokee capitals, and a Latin one of Unicode 12.
    for (i, text) in ["ᲗᲑᲘᲚᲘᲡᲘ", "ꭰꭱꭲ ꭳꭴꭵ", "Ꞻlaf"].iter().enumerate() {
        let id = x.doc(&format!("{i}.txt"), text);
        let file = vec![format!("{i}.txt")];
        for q in [text.to_string(), text.to_lowercase(), text.to_uppercase()] {
            assert_eq!(x.find(&q), file, "{q}");
        }
        assert!(!snippet_of(&x, text).is_empty());
        // Taken out again whole.
        assert!(x.s.delete_text(id).unwrap());
        assert!(x.find(text).is_empty());
    }
    let c = raw(&x.content_path());
    c.execute_batch("CREATE VIRTUAL TABLE temp.words USING fts5vocab(main, texts, row)")
        .unwrap();
    assert_eq!(number(&c, "SELECT count(*) FROM temp.words"), 0);
}

// ---- Re-keying after a names rebuild ----

/// A file for the re-key tests: name, device, inode, modification time.
type File<'a> = (&'a str, u64, u64, i64);

/// Makes a new names index at `db` holding `files` (all 100 bytes), numbered in order.
fn names_of(db: &Path, files: &[File]) -> (Store, Vec<i64>) {
    store::delete_index(db, store::APPLICATION_ID).unwrap();
    let s = Store::open(db).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    let ids = files
        .iter()
        .map(|&(name, dev, ino, mtime)| {
            let st = Stat {
                dev,
                is_dir: false,
                size: 100,
                mtime,
                ino,
            };
            s.put(root, name.as_bytes(), &st, g).unwrap().id
        })
        .collect();
    (s, ids)
}

/// What `lstat` says of `files` (by name): the time's nanoseconds, and the change time.
fn on_disk(files: &[File], ns: i64, ctime_ns: i64) -> impl Fn(&Path) -> Option<Identity> {
    let files: Vec<(String, u64, u64, i64)> = files
        .iter()
        .map(|&(n, dev, ino, m)| (n.to_string(), dev, ino, m))
        .collect();
    move |path| {
        let (_, dev, ino, mtime) = files.iter().find(|f| path.ends_with(&f.0))?;
        Some(Identity {
            dev: *dev,
            ino: *ino,
            size: 100,
            mtime_ns: mtime * 1_000_000_000 + ns,
            ctime_ns,
        })
    }
}

/// Stores each of `old`'s name as its text, rebuilds the names index with `new` and
/// re-keys: what that did, and the text each new file is found by.
fn rekeyed(old: &[File], new: &[File]) -> (content::Rekeyed, Vec<(String, String)>) {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let (s, ids) = names_of(&db, old);
    s.attach_content(&t.path("content.sqlite")).unwrap();
    for (&(name, dev, ino, mtime), id) in old.iter().zip(ids) {
        let identity = Identity {
            dev,
            ino,
            size: 100,
            mtime_ns: mtime * 1_000_000_000 + 5,
            ctime_ns: 0,
        };
        s.put_text(id, &identity, "text", 1, &format!("text {name}"))
            .unwrap();
    }
    drop(s);
    let (s, ids) = names_of(&db, new);
    s.attach_content(&t.path("content.sqlite")).unwrap();
    let done = s.rekey_content_by(&on_disk(new, 5, 0)).unwrap();
    let mut found = Vec::new();
    for &(name, ..) in old {
        let text = format!("text {name}");
        let hits = content::search_content(&s, &parse(&text), 20, &|_| true, Budget::unlimited())
            .unwrap()
            .hits;
        found.extend(names(&hits).into_iter().map(|file| (file, name.to_string())));
    }
    // The rows have the files' devices now, so the next look at them finds no change.
    for (&(_, dev, ..), id) in new.iter().zip(ids) {
        if let Some(identity) = s.text_identity(id).unwrap() {
            assert_eq!(identity.dev, dev);
        }
    }
    found.sort();
    (done, found)
}

#[test]
fn a_rekey_ignores_the_device_unless_several_files_match() {
    let pairs = |v: &[(&str, &str)]| -> Vec<(String, String)> {
        v.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect()
    };
    let done = |kept, dropped| content::Rekeyed { kept, dropped };
    // The disk got another number at this boot.
    assert_eq!(
        rekeyed(
            &[("one", 7, 11, 500), ("two", 7, 12, 500)],
            &[("new2", 8, 12, 500), ("new1", 8, 11, 500)]
        ),
        (done(2, 0), pairs(&[("new1", "one"), ("new2", "two")]))
    );
    // Two disks with the same inode, size and time: the device decides.
    assert_eq!(
        rekeyed(
            &[("one", 1, 11, 500), ("two", 2, 11, 500)],
            &[("new2", 2, 11, 500), ("new1", 1, 11, 500)]
        ),
        (done(2, 0), pairs(&[("new1", "one"), ("new2", "two")]))
    );
    // It decides for one of them; the other isn't given what is left over.
    assert_eq!(
        rekeyed(
            &[("one", 1, 11, 500), ("two", 2, 11, 500)],
            &[("new3", 3, 11, 500), ("new1", 1, 11, 500)]
        ),
        (done(1, 1), pairs(&[("new1", "one")]))
    );
    // It can't: nothing is guessed, from either side.
    assert_eq!(
        rekeyed(
            &[("one", 1, 11, 500)],
            &[("new3", 3, 11, 500), ("new4", 4, 11, 500)]
        ),
        (done(0, 1), Vec::new())
    );
    assert_eq!(
        rekeyed(
            &[("one", 1, 11, 500), ("two", 2, 11, 500)],
            &[("new3", 3, 11, 500)]
        ),
        (done(0, 2), Vec::new())
    );
    // Hard links are one file, so each takes a text, whatever the number.
    let (links, found) = rekeyed(
        &[("one", 1, 11, 500), ("two", 1, 11, 500)],
        &[("new1", 3, 11, 500), ("new2", 3, 11, 500)],
    );
    assert_eq!((links, found.len()), (done(2, 0), 2));
}

/// Files renamed after the crawl, before the re-key (`b` to `c`, `a` to `b`): the row `b` is
/// still the old `b`'s, which its event will move to `c`, so it doesn't get the text of what is
/// at `b` now.
#[test]
fn a_rekey_goes_by_what_the_row_says_too() {
    let t = TempDir::new();
    let (db, content_db) = (t.path("index.sqlite"), t.path("content.sqlite"));
    let files = [("a.txt", 1, 11, 500), ("b.txt", 1, 12, 500)];
    let (s, ids) = names_of(&db, &files);
    s.attach_content(&content_db).unwrap();
    for (&(name, ..), id) in files.iter().zip(ids) {
        let identity = on_disk(&files, 5, 0)(&Path::new("/r").join(name)).unwrap();
        s.put_text(id, &identity, "text", 1, &format!("of {}", identity.ino))
            .unwrap();
    }
    drop(s);
    let (s, ids) = names_of(&db, &files);
    s.attach_content(&content_db).unwrap();
    let now = [("b.txt", 1, 11, 500), ("c.txt", 1, 12, 500)];
    s.rekey_content_by(&on_disk(&now, 5, 0)).unwrap();
    let root = s.find(Path::new("/r")).unwrap().unwrap();
    let g = s.generation().unwrap();
    s.move_row(ids[1], root, b"c.txt", g).unwrap();
    s.move_row(ids[0], root, b"b.txt", g).unwrap();
    for (inode, right) in [("11", "b.txt"), ("12", "c.txt")] {
        let hits = content::search_content(&s, &parse(inode), 20, &|_| true, Budget::unlimited())
            .unwrap()
            .hits;
        assert!(
            names(&hits).iter().all(|n| n == right),
            "{inode}: {:?}",
            names(&hits)
        );
    }
    let queued = "SELECT count(*) FROM pending WHERE id IN (SELECT entry FROM docs)";
    let c = raw(&content_db);
    assert_eq!(
        number(&c, "SELECT count(*) FROM pending"),
        2,
        "both are read again"
    );
    assert_eq!(number(&c, queued), 0);
}

/// The texts a re-key drops aren't found any more, and leave the disk in `checkpoint`'s small
/// steps: all at once would hold up everything else.
#[test]
fn a_rekey_leaves_the_dropped_texts_to_checkpoint() {
    let t = TempDir::new();
    let (db, content_db) = (t.path("index.sqlite"), t.path("content.sqlite"));
    let named: Vec<String> = (0..30).map(|i| format!("{i}.txt")).collect();
    let files: Vec<File> = (11..)
        .zip(&named)
        .map(|(ino, n)| (n.as_str(), 1, ino, 500))
        .collect();
    let (s, ids) = names_of(&db, &files);
    s.attach_content(&content_db).unwrap();
    let text = "quokka words to fill it ".repeat(700);
    for (&(name, ..), id) in files.iter().zip(ids) {
        let identity = on_disk(&files, 5, 0)(&Path::new("/r").join(name)).unwrap();
        s.put_text(id, &identity, "text", 1, &text).unwrap();
    }
    // The second's had let go of its file before: it isn't taken back, but read again.
    let second = s.find(Path::new("/r/1.txt")).unwrap().unwrap();
    s.delete_subtree(second).unwrap();
    s.settle_noted().unwrap();
    drop(s);
    // All but the first two are gone.
    let (s, ids) = names_of(&db, &files[..2]);
    s.attach_content(&content_db).unwrap();
    s.take_deleted();
    let done = s.rekey_content_by(&on_disk(&files[..2], 5, 0)).unwrap();
    assert_eq!(done, content::Rekeyed { kept: 1, dropped: 28 });
    assert_eq!(
        number(&raw(&content_db), "SELECT sum(id) FROM pending"),
        ids[1],
        "the second"
    );
    let hits = content::search_content(&s, &parse("quokka"), 20, &|_| true, Budget::unlimited()).unwrap();
    assert_eq!(names(&hits.hits), ["0.txt"]);
    assert_eq!(s.content_totals().unwrap().0, 1);
    let left = || number(&raw(&content_db), "SELECT count(*) FROM bodies");
    assert_eq!(left(), 30, "none deleted yet");
    assert!(s.take_deleted() && s.owes_texts(), "a checkpoint is owed");
    let mut calls = 0;
    while !s.checkpoint().unwrap() {
        calls += 1;
    }
    assert!(calls >= 7, "{calls} calls");
    assert_eq!(left(), 1);
}

/// After a names rebuild, until the re-key, an id is another file's: a change of that one says
/// nothing of the text. From the re-key on it does.
#[test]
fn a_change_before_the_rekey_takes_no_other_files_text() {
    let t = TempDir::new();
    let (db, content_db) = (t.path("index.sqlite"), t.path("content.sqlite"));
    let old = [("a.txt", 1, 11, 500)];
    let (s, ids) = names_of(&db, &old);
    s.attach_content(&content_db).unwrap();
    let identity = on_disk(&old, 5, 0)(Path::new("/r/a.txt")).unwrap();
    s.put_text(ids[0], &identity, "text", 1, "an okapi").unwrap();
    drop(s);
    let new = [
        ("download.part", 1, 70, 500),
        ("other", 1, 71, 500),
        ("a.txt", 1, 11, 500),
    ];
    let (s, new_ids) = names_of(&db, &new);
    assert_eq!(new_ids[0], ids[0], "the document's old id");
    s.attach_content(&content_db).unwrap();
    let root = s.find(Path::new("/r")).unwrap().unwrap();
    let g = s.generation().unwrap();
    let mut st = Stat {
        dev: 1,
        is_dir: false,
        size: 200,
        mtime: 501,
        ino: 70,
    };
    s.put(root, b"download.part", &st, g).unwrap();
    s.delete_subtree(new_ids[0]).unwrap();
    s.checkpoint().unwrap();
    let done = s.rekey_content_by(&on_disk(&new, 5, 0)).unwrap();
    assert_eq!(done, content::Rekeyed { kept: 1, dropped: 0 });
    let found = || {
        content::search_content(&s, &parse("okapi"), 20, &|_| true, Budget::unlimited())
            .unwrap()
            .hits
            .len()
    };
    assert_eq!(found(), 1);
    st.ino = 11;
    s.put(root, b"a.txt", &st, g).unwrap();
    s.settle_noted().unwrap();
    assert_eq!(found(), 0, "followed again");
}

/// The re-key changes rows, not texts: they keep their ids.
#[test]
fn a_rekey_leaves_the_texts_where_they_are_and_empties_the_queue() {
    let t = TempDir::new();
    let (db, content_db) = (t.path("index.sqlite"), t.path("content.sqlite"));
    let files = [("one", 1, 11, 500), ("two", 1, 12, 500), ("three", 1, 13, 500)];
    let (s, ids) = names_of(&db, &files);
    s.attach_content(&content_db).unwrap();
    for (&(name, dev, ino, mtime), id) in files.iter().zip(ids) {
        let identity = Identity {
            dev,
            ino,
            size: 100,
            mtime_ns: mtime * 1_000_000_000,
            ctime_ns: 0,
        };
        s.put_text(id, &identity, "text", 1, &format!("tern {name}"))
            .unwrap();
    }
    drop(s);
    let texts = |c: &rusqlite::Connection| -> Vec<(i64, String, i64)> {
        c.prepare("SELECT b.id, b.text, d.ino FROM bodies b JOIN docs d ON d.id = b.id ORDER BY 1")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
    };
    let before = texts(&raw(&content_db));
    assert_eq!(before.len(), 3);
    raw(&content_db)
        .execute_batch("INSERT INTO pending VALUES (1, 5), (77, 5)")
        .unwrap();
    let (s, _) = names_of(&db, &[files[2], files[0], files[1]]);
    let look = on_disk(&files, 0, 0);
    s.attach_content(&content_db).unwrap();

    // One that fails at its last step leaves everything as it was, and no transaction.
    raw(&content_db)
        .execute_batch("CREATE TRIGGER fail BEFORE INSERT ON meta BEGIN SELECT RAISE(ABORT, 'fail'); END")
        .unwrap();
    let rows = |c: &rusqlite::Connection| number(c, "SELECT sum(entry * id) FROM docs");
    let old_rows = rows(&raw(&content_db));
    assert!(s.rekey_content_by(&look).is_err());
    assert!(!s.content_current().unwrap());
    assert_eq!(rows(&raw(&content_db)), old_rows);
    assert_eq!(number(&raw(&content_db), "SELECT count(*) FROM pending"), 2);
    raw(&content_db).execute_batch("DROP TRIGGER fail").unwrap();

    let done = s.rekey_content_by(&look).unwrap();
    assert_eq!(done, content::Rekeyed { kept: 3, dropped: 0 });
    assert_eq!(texts(&raw(&content_db)), before);
    assert_ne!(rows(&raw(&content_db)), old_rows);
    assert_eq!(number(&raw(&content_db), "SELECT count(*) FROM pending"), 0);
}

/// The names index knows a file's time in whole seconds; a re-key looks at the file itself.
#[test]
fn a_rekey_keeps_no_text_of_an_earlier_version() {
    let t = TempDir::new();
    let (db, content_db) = (t.path("index.sqlite"), t.path("content.sqlite"));
    let home = t.dir("home");
    let time = |ns: u32| std::time::UNIX_EPOCH + Duration::new(1_700_000_000, ns);
    let write = |name: &str, text: &str, ns: u32| {
        let path = home.join(name);
        // In place: the same inode.
        fs::write(&path, text).unwrap();
        let f = fs::OpenOptions::new().write(true).open(&path).unwrap();
        f.set_modified(time(ns)).unwrap();
        path
    };
    let files = ["edited.txt", "renamed.txt", "same.txt"];
    for name in files {
        write(name, "quokka one", 100);
    }
    let names = || {
        let s = Store::open(&db).unwrap();
        common::crawl_root(&s, &home);
        s
    };
    let s = names();
    s.attach_content(&content_db).unwrap();
    for name in files {
        let path = home.join(name);
        let id = s.find(&path).unwrap().unwrap();
        s.put_text(
            id,
            &Identity::of(&path).unwrap(),
            "text",
            1,
            &format!("quokka {name}"),
        )
        .unwrap();
    }
    drop(s);
    write("edited.txt", "quokka two", 200);
    fs::rename(home.join("renamed.txt"), home.join("moved.txt")).unwrap();
    store::delete_index(&db, store::APPLICATION_ID).unwrap();
    let s = names();
    s.attach_content(&content_db).unwrap();
    assert_eq!(
        s.rekey_content().unwrap(),
        content::Rekeyed { kept: 2, dropped: 1 }
    );
    let edited = s.find(&home.join("edited.txt")).unwrap().unwrap();
    assert_eq!(s.text_identity(edited).unwrap(), None);
    let c = raw(&content_db);
    assert_eq!(number(&c, "SELECT count(*) FROM pending"), 1);
    assert_eq!(number(&c, "SELECT id FROM pending"), edited, "read again");
    for name in ["moved.txt", "same.txt"] {
        let path = home.join(name);
        let id = s.find(&path).unwrap().unwrap();
        // What the file is now, its change time too.
        assert_eq!(s.text_identity(id).unwrap(), Identity::of(&path), "{name}");
    }
}

/// One document and one file that agree on inode, size and time, on disks with different
/// numbers: the change time tells a new number for the disk from another file.
#[test]
fn a_rekey_doesnt_take_a_file_on_another_disk_for_the_document() {
    for (ctime_ns, kept) in [(3, 1), (4, 0)] {
        let t = TempDir::new();
        let db = t.path("index.sqlite");
        let (old, new) = ([("one", 1, 11, 500)], [("copy", 2, 11, 500)]);
        let (s, ids) = names_of(&db, &old);
        s.attach_content(&t.path("content.sqlite")).unwrap();
        let mut identity = on_disk(&old, 5, 3)(Path::new("/r/one")).unwrap();
        s.put_text(ids[0], &identity, "text", 1, "an okapi").unwrap();
        drop(s);
        let (s, ids) = names_of(&db, &new);
        s.attach_content(&t.path("content.sqlite")).unwrap();
        let done = s.rekey_content_by(&on_disk(&new, 5, ctime_ns)).unwrap();
        assert_eq!((done.kept, done.dropped), (kept, 1 - kept));
        identity.dev = 2;
        assert_eq!(s.text_identity(ids[0]).unwrap(), (kept == 1).then_some(identity));
        let c = raw(&t.path("content.sqlite"));
        assert_eq!(number(&c, "SELECT count(*) FROM pending"), 1 - kept as i64);
    }
}

#[test]
fn a_names_rebuild_rekeys_the_text_to_new_ids() {
    let t = TempDir::new();
    let names_db = t.path("index.sqlite");
    let content_db = t.path("content.sqlite");
    let files = [
        ("alpha.txt", 11u64, 500i64, "alpha text mentions ocelot"),
        ("beta.txt", 12, 600, "beta text mentions narwhal"),
        ("gamma.txt", 13, 700, "gamma text mentions axolotl"),
        ("delta.txt", 14, 800, "delta text mentions tapir"),
    ];
    let stat = |ino: u64, mtime: i64| Stat {
        dev: 7,
        is_dir: false,
        size: 100,
        mtime,
        ino,
    };
    let old_ids: Vec<i64>;
    {
        let s = Store::open(&names_db).unwrap();
        s.attach_content(&content_db).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        old_ids = files
            .iter()
            .map(|(name, ino, mtime, text)| {
                let id = s.put(root, name.as_bytes(), &stat(*ino, *mtime), g).unwrap().id;
                let identity = Identity {
                    dev: 7,
                    ino: *ino,
                    size: 100,
                    mtime_ns: mtime * 1_000_000_000 + 999_999_999,
                    ctime_ns: 1,
                };
                s.put_text(id, &identity, "text", 1, text).unwrap();
                id
            })
            .collect();
        assert_eq!(s.content_totals().unwrap().0, 4);
        s.checkpoint().unwrap();
    }
    // The names index is rebuilt (a schema bump): a new incarnation, the files found
    // in another order, so other ids. gamma changed meanwhile; delta is gone; a new
    // file took gamma's old id.
    store::delete_index(&names_db, store::APPLICATION_ID).unwrap();
    let s = Store::open(&names_db).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    let beta = s.put(root, b"beta.txt", &stat(12, 600), g).unwrap().id;
    let alpha = s.put(root, b"alpha.txt", &stat(11, 500), g).unwrap().id;
    s.put(root, b"newcomer.txt", &stat(99, 900), g).unwrap();
    s.put(root, b"gamma.txt", &stat(13, 701), g).unwrap();
    // alpha and beta swapped ids.
    assert_eq!((alpha, beta), (old_ids[1], old_ids[0]), "ids moved and overlap");

    s.attach_content(&content_db).unwrap();
    assert!(!s.content_current().unwrap());
    let find = |q: &str| {
        names(
            &content::search_content(&s, &parse(q), 20, &|_| true, Budget::unlimited())
                .unwrap()
                .hits,
        )
    };
    // Old ids would point at the wrong files: nothing is found until the re-key.
    assert!(find("ocelot").is_empty());
    assert!(find("tapir").is_empty());

    let now = [
        ("alpha.txt", 7, 11, 500),
        ("beta.txt", 7, 12, 600),
        ("gamma.txt", 7, 13, 701),
    ];
    let r = s.rekey_content_by(&on_disk(&now, 999_999_999, 1)).unwrap();
    assert_eq!(r, content::Rekeyed { kept: 2, dropped: 2 });
    assert!(s.content_current().unwrap());
    assert_eq!(find("ocelot"), ["alpha.txt"]);
    assert_eq!(find("narwhal"), ["beta.txt"]);
    assert!(
        find("axolotl").is_empty(),
        "changed since: dropped, read again later"
    );
    assert!(find("tapir").is_empty(), "gone");
    assert_eq!(s.text_identity(alpha).unwrap().unwrap().ino, 11);
    assert_eq!(s.text_identity(beta).unwrap().unwrap().ino, 12);
    assert_eq!(s.content_totals().unwrap().0, 2);
    // Once linked, again is nothing to do.
    assert_eq!(s.rekey_content().unwrap(), content::Rekeyed::default());
    assert!(s.checkpoint().unwrap());
    let bytes = fs::read(&content_db).unwrap();
    assert!(!contains(&bytes, b"tapir") && !contains(&bytes, b"axolotl"));
}

// ---- Snippets ----

fn snippet_of(x: &Index, query: &str) -> String {
    let found = x.find_with(query, Budget::unlimited());
    let mut shown = content::merge(Vec::new(), &found.hits, content::RESULTS);
    content::snippets(
        &x.s,
        &parse(query).text,
        &mut shown,
        Instant::now() + Duration::from_secs(60),
    )
    .unwrap();
    shown[0].snippet.clone().unwrap()
}

fn assert_clean(s: &str) {
    for c in s.chars() {
        assert!(!c.is_control(), "control character {c:?} in {s:?}");
        assert!(
            !matches!(c, '\u{200B}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}'),
            "format character {c:?} in {s:?}"
        );
    }
}

#[test]
fn snippet_markers_and_bidi_controls_in_a_document_never_leak() {
    let mut x = Index::new();
    x.doc(
        "evil.txt",
        "start \u{2}fake\u{3} marker \u{1} cut and \u{202E}reversed\u{202C} text \u{2066}isolate\u{2069} \
         then\tthe\n\nmeerkat\u{200F} appears \u{200E}here",
    );
    let s = snippet_of(&x, "meerkat");
    assert_clean(&s);
    assert!(s.contains("meerkat appears here"), "{s}");
    assert!(s.contains("fake marker cut"), "{s}");
    assert!(s.contains("reversed text isolate then the meerkat"), "{s}");
}

#[test]
fn snippets_are_short_and_centred_on_the_first_match() {
    let mut x = Index::new();
    let before = (0..400).map(|i| format!("word{i}")).collect::<Vec<_>>().join(" ");
    let after = (0..400).map(|i| format!("tail{i}")).collect::<Vec<_>>().join(" ");
    x.doc("long.txt", &format!("{before} chinchilla {after}"));
    // Found by a prefix only: the scan matches prefixes as the query does.
    let s = snippet_of(&x, "chinchil");
    assert_clean(&s);
    assert!(s.starts_with('…') && s.ends_with('…'), "{s}");
    assert!(s.contains("chinchilla"), "{s}");
    assert!(s.chars().count() <= content::SNIPPET_CHARS + 2, "{s}");
    let at = s.chars().position(|c| c == 'c').unwrap();
    assert!((10..60).contains(&at), "near the middle: {s}");
    // The first match of any word, found with the index's folding; a prefix too.
    x.doc(
        "fr.txt",
        &format!(
            "{} Le RÉSUMÉ de la réunion, puis la documentation.",
            "mot ".repeat(300)
        ),
    );
    let s = snippet_of(&x, "resume documen");
    assert_clean(&s);
    assert!(s.contains("Le RÉSUMÉ de la réunion"), "{s}");
    let s = snippet_of(&x, "mot documen");
    assert!(s.contains("mot mot"), "the first match, of either word: {s}");
    // CJK: the pairs made for the index never show.
    x.doc("zh.txt", "北京是中华人民共和国的首都，也是政治中心。");
    let s = snippet_of(&x, "首都");
    assert_clean(&s);
    assert_eq!(s, "北京是中华人民共和国的首都，也是政治中心。");
}

#[test]
fn snippets_stop_at_the_deadline() {
    let mut x = Index::new();
    x.doc("a.txt", "lemur one");
    x.doc("b.txt", "lemur two");
    let found = x.find_with("lemur", Budget::unlimited());
    let mut shown: Vec<Shown> = content::merge(Vec::new(), &found.hits, content::RESULTS);
    content::snippets(&x.s, "lemur", &mut shown, Instant::now()).unwrap();
    assert_eq!(shown.len(), 2);
    assert!(shown.iter().all(|s| s.snippet.is_none()));
    let later = Instant::now() + Duration::from_secs(60);
    content::snippets(&x.s, "lemur", &mut shown, later).unwrap();
    assert!(shown.iter().all(|s| s.snippet.is_some()));
}

// ---- Not searched ----

#[test]
fn nothing_is_found_without_the_content_index() {
    let mut x = Index::new();
    x.doc("a.txt", "manatee");
    x.s.detach_content().unwrap();
    assert!(x.find("manatee").is_empty());
    x.s.attach_content(&x.content_path()).unwrap();
    assert_eq!(x.find("manatee"), ["a.txt"]);
}

#[test]
fn a_file_without_text_is_remembered_until_it_is_another() {
    let t = TempDir::new();
    let s = Store::open_with(&t.path("index.sqlite"), table()).unwrap();
    s.attach_content(&t.path("content.sqlite")).unwrap();
    let path = t.file("home/a.txt");
    common::crawl_root(&s, &t.path("home"));
    let id = s.find(&path).unwrap().unwrap();
    let identity = Identity::of(&path).unwrap();
    s.put_text(id, &identity, "text", 1, "a heron").unwrap();
    let queued = || -> i64 {
        rusqlite::Connection::open(t.path("content.sqlite"))
            .unwrap()
            .query_row("SELECT count(*) FROM pending", [], |r| r.get(0))
            .unwrap()
    };
    // Read as another file than is there: nothing is written, and the file is queued.
    let other = Identity { size: 5, ..identity };
    assert!(!s.put_without_text(id, &other, "text", 1, "crashed").unwrap());
    assert_eq!(s.doc(id).unwrap().unwrap().state, "ok");
    assert_eq!(queued(), 1);

    assert!(s.put_without_text(id, &identity, "text", 2, "crashed").unwrap());
    let doc = s.doc(id).unwrap().unwrap();
    assert_eq!(
        (doc.group.as_str(), doc.version, doc.state.as_str()),
        ("text", 2, "crashed")
    );
    assert_eq!(doc.identity, identity);
    assert_eq!((s.content_totals().unwrap(), queued()), ((0, 0), 0));

    // A text takes it off the queue too, and a part is marked as one.
    s.put_text(id, &other, "text", 1, "x").unwrap();
    assert_eq!(queued(), 1);
    let state = s
        .put_text_part(id, &identity, "text", 1, "a heron", true)
        .unwrap();
    assert_eq!((state, queued()), (DocState::Partial, 0));
    let state = s.put_text_part(id, &identity, "text", 1, "...", true).unwrap();
    assert_eq!(state, DocState::Empty);
}

#[test]
fn every_names_index_has_a_text_index_of_its_own() {
    let t = TempDir::new();
    let beside = |name: &str| content::path_beside(&t.path(name)).unwrap();
    assert_eq!(beside("index.sqlite"), t.path("content.sqlite"));
    assert_eq!(beside("a.sqlite"), t.path("a.sqlite.content"));
    assert_eq!(beside("b.sqlite"), t.path("b.sqlite.content"));
    // Beside the index itself, not beside a link to it.
    t.file("real/index.sqlite");
    symlink(t.path("real/index.sqlite"), t.path("link")).unwrap();
    assert_eq!(beside("link"), t.path("real/content.sqlite"));
}

#[test]
fn a_reader_attaches_only_an_index_of_texts_that_is_there() {
    let t = TempDir::new();
    let (names, texts) = (t.path("index.sqlite"), t.path("content.sqlite"));
    let s = Store::open_with(&names, table()).unwrap();
    let r = Store::open_read(&names).unwrap();
    assert!(!r.attach_content_read(&texts).unwrap());
    assert!(!r.has_content() && !texts.exists());
    fs::write(&texts, "notes").unwrap();
    assert!(matches!(r.attach_content_read(&texts), Err(Error::NotAnIndex)));
    assert!(matches!(r.attach_content_read(&names), Err(Error::NotAnIndex)));
    fs::remove_file(&texts).unwrap();
    s.attach_content(&texts).unwrap();
    assert!(r.attach_content_read(&texts).unwrap() && r.has_content());
    assert!(r.content_current().unwrap());
    assert!(r.delete_text(1).is_err(), "it can only read");
}
