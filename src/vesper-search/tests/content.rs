//! The content index (step 1a of the content-search plan): text normalisation across
//! scripts, the query builder, filters, the ranked and rowid reads, secure delete, the
//! application ids, re-keying after a names rebuild, and snippets.

mod common;

use common::TempDir;
use std::cell::Cell;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use vesper_search::content::{self, Budget, CONTENT_ROWS, Identity, Shown};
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
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(fs::metadata(&db).unwrap().permissions().mode() & 0o777, 0o600);
}

#[test]
fn deleting_through_a_link_deletes_the_index_it_points_to() {
    let t = TempDir::new();
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    let dir = t.path("real");
    fs::create_dir(&dir).unwrap();
    fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700)).unwrap();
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

// ---- Readers ----

#[test]
fn a_reader_beside_the_writer_searches_and_never_creates() {
    let mut x = Index::new();
    x.doc("a.txt", "capybara meadow");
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
    assert!(reader.put_text(1, &Identity::default(), "text", 1, "x").is_err());
}

// ---- Re-keying after a names rebuild ----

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

    let r = s.rekey_content().unwrap();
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
    // CJK: the zero-width spaces put in for the index never show.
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
