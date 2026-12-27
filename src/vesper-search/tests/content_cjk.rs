//! content_cjk.rs
//!
//! Search inside documents in scripts written without spaces between words (Chinese,
//! Japanese, Thai) and in Korean, whose words carry endings: what is found, and what
//! must not be. The documents are our own short sentences, written for this test; no
//! native speaker has checked them. `-- --nocapture` prints the table that
//! `docs/benchmarks/content-search-cjk-results.md` shows.
//!
//! Author: Kayyleb
//! Created: 2026-12-22
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::collections::BTreeMap;
use std::path::Path;
use std::time::{Duration, Instant};
use vesper_search::content::{self, Budget, Identity};
use vesper_search::query::parse;
use vesper_search::store::{Cleaning, Stat, Store};

/// (file, language, text)
const DOCS: &[(&str, &str, &str)] = &[
    (
        "zh-rent",
        "Chinese, simplified",
        "租房合同：甲方将位于北京市海淀区的房屋出租给乙方使用，租期两年，每月租金五千元。押金在合同结束后退还。",
    ),
    (
        "zh-tea",
        "Chinese, simplified",
        "周末我们去山里喝茶。绿茶清香，红茶温和，老板说今年的茶叶比去年好。",
    ),
    (
        "zh-sales",
        "Chinese, simplified",
        "第三季度销售报告显示，上海分公司的收入增长了百分之十二，主要来自Excel模板和iPhone配件的线上销售。",
    ),
    (
        "zh-wrap",
        "Chinese, simplified",
        "这份说明书介绍了洗衣\n机的安装方法和日常保\r\n养，请在使用前仔细阅读。",
    ),
    (
        "tw-travel",
        "Chinese, traditional",
        "下個月我們要去臺灣旅行，先到台北看故宮博物院，再坐火車去花蓮。請記得帶護照和雨傘。",
    ),
    (
        "tw-health",
        "Chinese, traditional",
        "醫院通知：健康檢查報告已經完成，請於週五上午到櫃檯領取，並攜帶身分證。",
    ),
    (
        "tw-library",
        "Chinese, traditional",
        "會議紀錄：圖書館將於九月延長開放時間，學生可以使用電腦室。",
    ),
    (
        "ja-minutes",
        "Japanese",
        "会議の議事録です。来年度の予算について、東京都の担当者と話し合いました。次回は水曜日に行います。",
    ),
    (
        "ja-recipe",
        "Japanese",
        "カレーライスの作り方。玉ねぎを炒めて、じゃがいもとにんじんを入れ、二十分ほど煮込みます。",
    ),
    (
        "ja-laptop",
        "Japanese",
        "新しいノートパソコンを買った。WindowsではなくLinuxを入れて、USBメモリから起動する。ＡＢＣ商事に見積もりを頼んだ。",
    ),
    (
        "ja-half",
        "Japanese",
        "ﾌﾟﾘﾝﾀｰの設定はｺﾝﾄﾛｰﾙﾊﾟﾈﾙから変更してください。",
    ),
    (
        "ja-wrap",
        "Japanese",
        "図書館の本は二週間まで借\nりることができます。人々は静かに読\n書をしています。",
    ),
    (
        "ko-school",
        "Korean",
        "우리 아이는 내년에 초등학교에 입학합니다. 학교에서 보내 준 안내문을 읽었습니다.",
    ),
    (
        "ko-recipe",
        "Korean",
        "김치찌개를 맛있게 끓이려면 돼지고기와 잘 익은 김치가 필요합니다.",
    ),
    (
        "ko-lease",
        "Korean",
        "임대차계약서에는 보증금과 월세가 적혀 있다. 계약기간은 2년이다.",
    ),
    (
        "th-travel",
        "Thai",
        "สัปดาห์หน้าเราจะไปเที่ยวเชียงใหม่ด้วยรถไฟ อย่าลืมเอาเสื้อกันหนาวไปด้วย",
    ),
    ("th-food", "Thai", "ร้านนี้ขายข้าวผัดกุ้งกับต้มยำ น้ำแข็งเปล่าไม่คิดเงิน"),
    (
        "th-lease",
        "Thai",
        "สัญญาเช่าบ้านมีอายุหนึ่งปี ผู้เช่าต้องจ่ายค่าเช่าทุกวันที่ห้าของเดือน",
    ),
    // Zero-width spaces between words, as some web pages and editors put them.
    (
        "th-meeting",
        "Thai",
        "การ\u{200B}ประชุม\u{200B}คณะกรรมการ\u{200B}จะ\u{200B}จัด\u{200B}ขึ้น\u{200B}ใน\u{200B}วันพุธ",
    ),
    (
        "en-invoice",
        "Latin and Cyrillic",
        "The quarterly invoice was approved by the finance committee in Berlin.",
    ),
    (
        "fr-memoire",
        "Latin and Cyrillic",
        "Le résumé de la réunion est prêt, les œuvres aussi.",
    ),
    (
        "ru-dogovor",
        "Latin and Cyrillic",
        "Договор аренды квартиры подписан в Москве.",
    ),
];

/// (language, query, the files it must find: all of them, and no others)
const QUERIES: &[(&str, &str, &[&str])] = &[
    ("Chinese, simplified", "茶", &["zh-tea"]),
    ("Chinese, simplified", "租", &["zh-rent"]),
    ("Chinese, simplified", "合同", &["zh-rent"]),
    ("Chinese, simplified", "北京", &["zh-rent"]),
    ("Chinese, simplified", "销售", &["zh-sales"]),
    ("Chinese, simplified", "保养", &["zh-wrap"]), // across a line break
    (
        "Chinese, simplified",
        "使用",
        &["zh-rent", "zh-wrap", "tw-library"],
    ),
    ("Chinese, simplified", "洗衣机", &["zh-wrap"]), // across a line break
    ("Chinese, simplified", "海淀区", &["zh-rent"]),
    ("Chinese, simplified", "分公司", &["zh-sales"]),
    ("Chinese, simplified", "销售报告", &["zh-sales"]),
    ("Chinese, simplified", "租房合同", &["zh-rent"]),
    ("Chinese, simplified", "Excel", &["zh-sales"]), // right after a Chinese letter
    ("Chinese, simplified", "Excel模板", &["zh-sales"]),
    ("Chinese, simplified", "iphone配件", &["zh-sales"]),
    ("Chinese, simplified", "合同 押金", &["zh-rent"]),
    ("Chinese, simplified", "上京", &[]),
    ("Chinese, simplified", "同合", &[]),
    ("Chinese, simplified", "租金额", &[]),
    ("Chinese, simplified", "用租", &[]),   // only across a comma
    ("Chinese, simplified", "茶绿茶", &[]), // only across a full stop
    ("Chinese, simplified", "销售合同", &[]),
    ("Chinese, traditional", "傘", &["tw-travel"]),
    ("Chinese, traditional", "旅行", &["tw-travel"]),
    ("Chinese, traditional", "報告", &["tw-health"]),
    ("Chinese, traditional", "電腦", &["tw-library"]),
    ("Chinese, traditional", "圖書館", &["tw-library"]),
    ("Chinese, traditional", "身分證", &["tw-health"]),
    ("Chinese, traditional", "故宮博物院", &["tw-travel"]),
    ("Chinese, traditional", "健康檢查", &["tw-health"]),
    ("Chinese, traditional", "館圖", &[]),
    ("Chinese, traditional", "護照合同", &[]),
    ("Japanese", "本", &["ja-wrap"]),
    ("Japanese", "予算", &["ja-minutes"]),
    ("Japanese", "京都", &["ja-minutes"]), // inside 東京都, as every substring search
    ("Japanese", "読書", &["ja-wrap"]),    // across a line break
    ("Japanese", "設定", &["ja-half"]),
    ("Japanese", "人々", &["ja-wrap"]),
    ("Japanese", "メモリ", &["ja-laptop"]),
    ("Japanese", "議事録", &["ja-minutes"]),
    ("Japanese", "東京都", &["ja-minutes"]),
    ("Japanese", "カレー", &["ja-recipe"]),
    ("Japanese", "ｶﾚｰ", &["ja-recipe"]),              // typed half-width
    ("Japanese", "ABC", &["ja-laptop"]),              // written full-width
    ("Japanese", "プリンター", &["ja-half"]),         // written half-width
    ("Japanese", "コントロールパネル", &["ja-half"]), // written half-width
    ("Japanese", "じゃがいも", &["ja-recipe"]),
    ("Japanese", "USBメモリ", &["ja-laptop"]),
    ("Japanese", "Linux", &["ja-laptop"]), // right after a kana letter
    ("Japanese", "Linuxを入れ", &["ja-laptop"]),
    ("Japanese", "借りる", &["ja-wrap"]), // across a line break
    ("Japanese", "ノートパソコン", &["ja-laptop"]),
    ("Japanese", "担当者 予算", &["ja-minutes"]),
    ("Japanese", "録議", &[]),
    ("Japanese", "ライカ", &[]),
    ("Japanese", "水曜日曜", &[]),
    ("Japanese", "京都の予算", &[]),
    ("Korean", "김", &["ko-recipe"]),
    ("Korean", "학교", &["ko-school"]),
    ("Korean", "김치", &["ko-recipe"]),
    ("Korean", "계약", &["ko-lease"]),
    ("Korean", "찌개", &["ko-recipe"]),  // inside a compound
    ("Korean", "계약서", &["ko-lease"]), // inside a compound
    ("Korean", "안내문", &["ko-school"]),
    ("Korean", "초등학교", &["ko-school"]),
    ("Korean", "돼지고기", &["ko-recipe"]),
    ("Korean", "학교 안내문", &["ko-school"]),
    ("Korean", "계약기간", &["ko-lease"]),
    ("Korean", "교학", &[]),
    ("Korean", "고기국", &[]),
    ("Korean", "김치계약", &[]),
    ("Thai", "ไฟ", &["th-travel"]),
    ("Thai", "น้ำ", &["th-food"]),
    ("Thai", "บ้าน", &["th-lease"]),
    ("Thai", "กุ้ง", &["th-food"]),
    ("Thai", "กุ", &["th-food"]), // กุ้ง before its tone mark is typed
    ("Thai", "รถไฟ", &["th-travel"]),
    ("Thai", "ที่ยว", &["th-travel"]),
    ("Thai", "ข้าวผัด", &["th-food"]),
    ("Thai", "ข้าวผั", &["th-food"]),      // as typed
    ("Thai", "เชียงใหม", &["th-travel"]), // before its tone mark is typed
    ("Thai", "เชียงใหม่", &["th-travel"]),
    ("Thai", "สัญญาเช่า", &["th-lease"]),
    ("Thai", "ประชุมคณะกรรมการ", &["th-meeting"]),
    ("Thai", "ผู้เช่า ค่าเช่า", &["th-lease"]),
    ("Thai", "ไฟรถ", &[]),
    ("Thai", "กรุงเทพ", &[]),
    ("Thai", "ข้าวต้ม", &[]),
    ("Latin and Cyrillic", "invoice", &["en-invoice"]),
    ("Latin and Cyrillic", "invo", &["en-invoice"]),
    ("Latin and Cyrillic", "Berlin", &["en-invoice"]),
    ("Latin and Cyrillic", "resume", &["fr-memoire"]),
    ("Latin and Cyrillic", "réunion", &["fr-memoire"]),
    ("Latin and Cyrillic", "москве", &["ru-dogovor"]),
    ("Latin and Cyrillic", "договор аренды", &["ru-dogovor"]),
    ("Latin and Cyrillic", "voice", &[]), // words, not substrings
    ("Latin and Cyrillic", "erl", &[]),
];

struct Index {
    _t: TempDir,
    s: Store,
}

fn index(docs: &[(&str, &str)]) -> Index {
    let t = TempDir::new();
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    s.attach_content(&t.path("content.sqlite")).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    for (i, (name, text)) in docs.iter().enumerate() {
        let ino = 100 + i as u64;
        let st = Stat {
            dev: 1,
            is_dir: false,
            size: 1,
            mtime: 1000,
            ino,
        };
        let id = s.put(root, name.as_bytes(), &st, g).unwrap().id;
        let identity = Identity {
            ino,
            size: 1,
            mtime_ns: 1000 * 1_000_000_000,
            ..Identity::default()
        };
        s.put_text(id, &identity, "text", 1, text).unwrap();
    }
    Index { _t: t, s }
}

impl Index {
    /// The files `query` finds, sorted, and the snippet of each.
    fn find(&self, query: &str) -> Vec<(String, Option<String>)> {
        let hits = content::search_content(&self.s, &parse(query), 50, &|_| true, Budget::unlimited())
            .unwrap()
            .hits;
        let mut shown = content::merge(Vec::new(), &hits, content::RESULTS);
        let far = Instant::now() + Duration::from_secs(60);
        content::snippets(&self.s, &parse(query).text, &mut shown, far).unwrap();
        let mut out: Vec<_> = shown
            .into_iter()
            .map(|s| {
                (
                    s.hit.path.file_name().unwrap().to_string_lossy().into_owned(),
                    s.snippet,
                )
            })
            .collect();
        out.sort();
        out
    }

    fn names(&self, query: &str) -> Vec<String> {
        self.find(query).into_iter().map(|(n, _)| n).collect()
    }
}

/// Characters a reader counts: letters with their marks, half-width voicing included.
fn letters(q: &str) -> usize {
    use unicode_normalization::UnicodeNormalization;
    use unicode_normalization::char::is_combining_mark;
    q.nfkc()
        .nfc()
        .filter(|c| !is_combining_mark(*c) && !c.is_whitespace())
        .count()
}

#[test]
fn every_query_finds_its_documents_and_no_others() {
    let docs: Vec<(&str, &str)> = DOCS.iter().map(|d| (d.0, d.2)).collect();
    let x = index(&docs);
    /// By length class (found, to find), and the false matches.
    type Row = ([(usize, usize); 4], usize);
    let mut table: BTreeMap<&str, Row> = BTreeMap::new();
    let mut wrong = Vec::new();
    for (lang, query, want) in QUERIES {
        let got = x.names(query);
        let row = table.entry(lang).or_default();
        let class = letters(query).clamp(1, 4) - 1;
        row.0[class].0 += want.iter().filter(|w| got.iter().any(|g| g == *w)).count();
        row.0[class].1 += want.len();
        row.1 += got.iter().filter(|g| !want.contains(&g.as_str())).count();
        let mut sorted: Vec<&str> = want.to_vec();
        sorted.sort_unstable();
        // Single characters aren't searched (`one_character_isnt_searched`).
        if got != sorted && !(got.is_empty() && class == 0) {
            wrong.push(format!("{query:?}: found {got:?}, expected {sorted:?}"));
        }
    }
    println!("| Language | 1 | 2 | 3 | 4 or more | False matches |\n|---|---|---|---|---|---|");
    for (lang, (r, wrong)) in &table {
        let cell = |i: usize| match r[i] {
            (_, 0) => "-".to_string(),
            (a, b) => format!("{a} of {b}"),
        };
        println!(
            "| {lang} | {} | {} | {} | {} | {wrong} |",
            cell(0),
            cell(1),
            cell(2),
            cell(3)
        );
    }
    assert!(wrong.is_empty(), "\n{}", wrong.join("\n"));
}

/// Every query is found from its second letter on, as it is typed: no longer beginning
/// loses a document that a shorter one or the whole query finds.
#[test]
fn a_query_finds_its_documents_as_it_is_typed() {
    let docs: Vec<(&str, &str)> = DOCS.iter().map(|d| (d.0, d.2)).collect();
    let x = index(&docs);
    let mut lost = Vec::new();
    for (lang, query, want) in QUERIES {
        // Latin words are found from three letters (`PREFIX_MIN`), not two.
        if *lang == "Latin and Cyrillic" || query.is_ascii() || query.contains(' ') {
            continue;
        }
        for (end, _) in query.char_indices().skip(1) {
            let typed = &query[..end];
            // A Latin word on the way, or one letter.
            if letters(typed) < 2 || typed.chars().next_back().unwrap().is_ascii() {
                continue;
            }
            let got = x.names(typed);
            for w in want.iter().filter(|w| !got.iter().any(|g| g == *w)) {
                lost.push(format!("{typed:?} (for {query:?}) should find {w}"));
            }
        }
    }
    assert!(lost.is_empty(), "\n{}", lost.join("\n"));
}

#[test]
fn snippets_show_the_text_as_it_was_written() {
    let docs: Vec<(&str, &str)> = DOCS.iter().map(|d| (d.0, d.2)).collect();
    let x = index(&docs);
    // The index and the snippet scan agree on where words are: every match has one.
    for (_, query, _) in QUERIES {
        for (name, snippet) in x.find(query) {
            assert!(snippet.is_some(), "{query:?} in {name}");
        }
    }
    // The match is placed, in a text long enough to be cut.
    let filler = "これは長い文章の一部です。".repeat(200);
    for (text, query, shown) in [
        ("ﾌﾟﾘﾝﾀｰの電源", "プリンター", "ﾌﾟﾘﾝﾀｰの電源"),
        ("ＡＢＣ商事の見積", "abc商事", "ＡＢＣ商事の見積"),
        ("洗衣\n机的保养", "洗衣机", "洗衣 机的保养"),
        ("新しいExcel表を開く", "excel表", "Excel表を開く"),
        ("초등학교에서 만나요", "학교에서", "초등학교에서 만나요"),
        ("ต้มยำกุ้งน้ำข้น", "กุ้งน้ำ", "ต้มยำกุ้งน้ำข้น"),
    ] {
        let x = index(&[("a", &format!("{filler}{text}。{filler}"))]);
        let snippet = x.find(query).remove(0).1.unwrap();
        assert!(snippet.contains(shown), "{query:?}: {snippet}");
        assert!(snippet.starts_with('…') && snippet.ends_with('…'), "{snippet}");
        assert!(snippet.chars().count() <= content::SNIPPET_CHARS + 2, "{snippet}");
    }
}

/// One letter alone isn't searched: it would match nearly every document in its script, and
/// take longer than the whole budget. In a longer query it is left out until the next letter
/// is typed. Right after a Latin word or a number it counts.
#[test]
fn one_letter_alone_isnt_searched() {
    let x = index(&[
        ("a", "茶と水、2026年度の予算"),
        ("b", "水だけ、2026 年 5 月"),
        ("c", "กินน้ำ"),
        ("d", "2025年 表"),
    ]);
    for q in ["茶", "가", "กิ", "น้", "กิ้", "茶 水", "茶。"] {
        assert_eq!(content::match_expr(q), None, "{q:?}");
    }
    assert_eq!(x.names("水だ 茶"), ["b"]);
    assert_eq!(x.names("2026年"), ["a", "b"]);
    assert_eq!(x.names("2026年度"), ["a"]);
    assert_eq!(x.names("5月"), ["b"]);
    assert_eq!(x.names("年度の"), ["a"]);
}

/// Puts files with the ids 1 to `last` in the names index, without inode numbers: only files
/// it has get a text, and attaching deletes the texts of others.
fn files(names_db: &Path, last: i64) {
    rusqlite::Connection::open(names_db)
        .unwrap()
        .execute(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?1)
             INSERT INTO entries(id, parent, raw, lname, is_dir, size, mtime, gen, ext, kinds, initials)
             SELECT i, 999999, CAST('f' || i AS BLOB), 'f' || i, 0, 0, 0, 0, '', 0, '' FROM n",
            [last],
        )
        .unwrap();
}

/// Taking a text out needs the same pairs that were put in: nothing is left in the file,
/// and FTS5's index is still sound.
#[test]
fn a_deleted_text_leaves_no_letters_behind() {
    let t = TempDir::new();
    let db = t.path("content.sqlite");
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    files(&t.path("index.sqlite"), DOCS.len() as i64);
    s.attach_content(&db).unwrap();
    let id = Identity::default();
    for (i, (_, _, text)) in DOCS.iter().enumerate() {
        s.put_text(1 + i as i64, &id, "text", 1, text).unwrap();
    }
    let c = rusqlite::Connection::open(&db).unwrap();
    c.execute_batch("CREATE VIRTUAL TABLE temp.words USING fts5vocab(main, texts, row)")
        .unwrap();
    let terms = || -> Vec<String> {
        c.prepare("SELECT term FROM words")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
    };
    let gone = ["旅行", "議事", "プリ", "김치", "ข้า", "าว", "茶"];
    let before = terms();
    for word in gone {
        assert!(before.iter().any(|t| t.starts_with(word)), "{word} was there");
    }
    // Replaced, then all but the first deleted.
    s.put_text(2, &id, "text", 1, "新しいﾌﾟﾘﾝﾀｰ").unwrap();
    for i in 1..DOCS.len() {
        assert!(s.delete_text(1 + i as i64).unwrap());
    }
    assert!(s.checkpoint().unwrap());
    // From a new connection: in SQLite 3.46 the check goes by what `c` read before the changes,
    // and calls a sound index damaged. What `c` reads now is right.
    rusqlite::Connection::open(&db)
        .unwrap()
        .execute("INSERT INTO texts(texts) VALUES ('integrity-check')", [])
        .unwrap();
    let after = terms();
    assert!(after.iter().any(|t| t == "租房"));
    for word in gone {
        assert!(!after.iter().any(|t| t.starts_with(word)), "{word}");
    }
    let bytes = std::fs::read(&db).unwrap();
    for gone in ["故宮博物院", "議事録", "김치찌개", "เชียงใหม่"] {
        assert!(!bytes.windows(gone.len()).any(|w| w == gone.as_bytes()), "{gone}");
    }
}

/// Words whose text is lost (damage) can't be taken out one by one: the index is made
/// again. So is one of schema 1, whose letters were indexed one by one, and one made with
/// another Unicode version, which may split words elsewhere.
#[test]
fn an_index_whose_words_cant_be_taken_out_is_made_again() {
    let t = TempDir::new();
    let db = t.path("content.sqlite");
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    files(&t.path("index.sqlite"), 1);
    for damage in [
        "DELETE FROM bodies",
        "UPDATE meta SET value = value - 1 WHERE key = 'unicode'",
        "DROP TABLE texts; DROP TABLE bodies;
         CREATE VIRTUAL TABLE texts USING fts5(text, prefix='3');
         INSERT INTO texts(rowid, text) SELECT id, '東京' FROM docs;
         UPDATE meta SET value = 1 WHERE key = 'schema'",
    ] {
        s.attach_content(&db).unwrap();
        s.put_text(1, &Identity::default(), "text", 1, "東京都").unwrap();
        s.detach_content().unwrap();
        rusqlite::Connection::open(&db)
            .unwrap()
            .execute_batch(damage)
            .unwrap();
        s.attach_content(&db).unwrap();
        assert_eq!(s.content_totals().unwrap(), (0, 0), "{damage}");
        assert_eq!(s.text_identity(1).unwrap(), None, "its file is read again");
        s.put_text(1, &Identity::default(), "text", 1, "東京都").unwrap();
        assert_eq!(s.content_totals().unwrap(), (1, 9));
        s.delete_content(&db).unwrap();
    }
}

/// A letter with a variation selector is the letter, in the text or in the query, in every
/// script; the snippet shows the text as it was written.
#[test]
fn variation_selectors_make_no_difference() {
    for (with, without) in [
        ("葛\u{E0100}飾区", "葛飾区"),
        ("葛飾\u{E0101}区", "葛飾区"),
        ("か\u{FE00}ばん", "かばん"),
        ("학\u{FE00}교에서", "학교에서"),
        ("กิ\u{FE00}โล", "กิโล"),
        ("file\u{FE0E}name", "filename"),
        ("Моск\u{FE0F}ва", "Москва"),
    ] {
        let x = index(&[
            ("with", &format!("a {with} b")),
            ("without", &format!("a {without} b")),
        ]);
        for q in [with, without] {
            let found = x.find(q);
            assert_eq!(found.len(), 2, "{q:?}");
            assert!(found[0].1.as_ref().unwrap().contains(with), "{q:?}");
            assert!(found[1].1.as_ref().unwrap().contains(without), "{q:?}");
        }
    }
}

/// Characters newer than SQLite's Unicode tables (most emoji) end a word, with or without
/// letters for pairs in the same text, and in a query.
#[test]
fn emoji_end_a_word_in_any_text() {
    let x = index(&[
        ("alone", "say hello🤖 world"),
        ("mixed", "東京 hello🤖 world"),
        ("inside", "say hello🤖world"),
        ("letters", "東京🤖大阪"),
    ]);
    for q in ["hello", "hello🤖", "🤖hello", "hello world", "hello🤖world"] {
        assert_eq!(x.names(q), ["alone", "inside", "mixed"], "{q:?}");
    }
    for q in ["東京🤖", "東京🤖大阪", "🤖大阪"] {
        assert!(x.names(q).contains(&"letters".to_string()), "{q:?}");
    }
    assert!(x.names("京大").is_empty());
}

/// `5กิโล` while its marks and next letters are typed.
#[test]
fn a_letter_after_a_number_is_found_before_its_marks() {
    let x = index(&[("kilo", "ข้าว 5กิโล"), ("other", "ข้าว 7กิโล")]);
    for q in ["5ก", "5กิ", "5กิโ", "5กิโล"] {
        assert_eq!(x.names(q), ["kilo"], "{q:?}");
    }
}

/// A row of FTS5's own table that lists the texts, lost by damage: whether the index still
/// holds the text's words can't be told, so all of it is made again, and nothing of them stays.
#[test]
fn an_index_that_lost_track_of_a_text_is_made_again() {
    let t = TempDir::new();
    let db = t.path("content.sqlite");
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    files(&t.path("index.sqlite"), 2);
    let found = || -> i64 {
        rusqlite::Connection::open(&db)
            .unwrap()
            .query_row("SELECT count(*) FROM texts WHERE texts MATCH '東京'", [], |r| {
                r.get(0)
            })
            .unwrap()
    };
    for damage in [
        "DELETE FROM texts_docsize WHERE id = 1",
        "INSERT INTO texts(texts, rowid, text) VALUES ('delete', 1, '東京 京都 都')",
    ] {
        s.attach_content(&db).unwrap();
        for (entry, text) in [(1, "東京都"), (2, "大阪府")] {
            s.put_text(entry, &Identity::default(), "text", 1, text).unwrap();
        }
        assert_eq!(found(), 1);
        s.detach_content().unwrap();
        let c = rusqlite::Connection::open(&db).unwrap();
        // Some builds of SQLite don't let FTS5's own tables be changed otherwise.
        c.set_db_config(rusqlite::config::DbConfig::SQLITE_DBCONFIG_DEFENSIVE, false)
            .unwrap();
        c.execute_batch(damage).unwrap();
        drop(c);
        s.attach_content(&db).unwrap();
        assert_eq!(found(), 0, "{damage}");
        // Both files are read again.
        assert_eq!(s.content_totals().unwrap(), (0, 0));
        assert_eq!(
            (s.text_identity(1).unwrap(), s.text_identity(2).unwrap()),
            (None, None)
        );
    }
}

/// Generated words, the same every time.
struct Words(u64);

impl Words {
    fn next(&mut self, n: u64) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 33) % n
    }

    /// About 500 Latin words that start with `start`, and 500 Han letters from `han` on.
    fn text(&mut self, start: &str, han: u32) -> String {
        let mut out = String::new();
        for _ in 0..500 {
            out.push_str(start);
            out.extend((0..8).map(|_| char::from(b'a' + self.next(16) as u8)));
            out.push(' ');
            out.extend((0..2).filter_map(|_| char::from_u32(han + self.next(0x800) as u32)));
            out.push(' ');
        }
        out
    }
}

/// The page keys of the index that hold a word of the deleted texts, or its beginning.
fn traces(db: &Path) -> Vec<Vec<u8>> {
    let c = rusqlite::Connection::open(db).unwrap();
    let mut st = c.prepare("SELECT term FROM texts_idx").unwrap();
    let keys = st.query_map([], |r| r.get::<_, Vec<u8>>(0)).unwrap();
    keys.map(|k| k.unwrap())
        .filter(|k| {
            let word = k.get(1..).unwrap_or_default();
            // Deleted words start with `qz`, or with a letter from U+5000 to U+57FF.
            word.starts_with(b"qz") || word.len() >= 2 && word[0] == 0xE5 && word[1] < 0xA0
        })
        .collect()
}

/// That a test has something to clean: SQLite before 3.55 leaves traces of what is deleted.
/// Later ones may leave none; then the rest of the test still holds, with less to show.
fn leaves_traces(any: bool) {
    assert!(any || rusqlite::version_number() >= 3_055_000, "nothing to clean");
}

/// FTS5's secure-delete leaves a deleted word that began a page of the index as the page's
/// key. `clean_index` takes those out too, in steps, and nothing of the words is left in the
/// file; also in an index of one segment, after a delete or a crash halfway, and at once
/// when there is nothing to do.
#[test]
fn cleaning_the_index_takes_out_the_last_traces_of_deleted_words() {
    let t = TempDir::new();
    let db = t.path("content.sqlite");
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    files(&t.path("index.sqlite"), 501);
    s.attach_content(&db).unwrap();
    let id = Identity::default();
    let mut words = Words(1);
    let mut store = |from: i64, to: i64| {
        s.begin().unwrap();
        for i in from..to {
            let gone = i % 10 == 0;
            let text = if gone {
                words.text("qz", 0x5000)
            } else {
                words.text("a", 0x6000)
            };
            s.put_text(i, &id, "text", 1, &text).unwrap();
        }
        s.commit().unwrap();
    };
    let delete = |from: i64, to: i64| {
        for i in (from..to).filter(|i| i % 10 == 0) {
            assert!(s.delete_text(i).unwrap());
        }
    };
    // Steps of 16 pages until nothing is left, in one clean-up or, if one ended with traces
    // left, more; how many steps it took.
    let clean = || {
        (1..10_000)
            .find(|_| s.clean_index(16).unwrap() == Cleaning::Clean)
            .unwrap()
    };
    let sound = || {
        assert!(!s.index_stale().unwrap());
        assert!(s.checkpoint().unwrap());
        assert_eq!(traces(&db), Vec::<Vec<u8>>::new());
        let c = rusqlite::Connection::open(&db).unwrap();
        c.execute("INSERT INTO texts(texts) VALUES ('integrity-check')", [])
            .unwrap();
        let (bodies, texts): (i64, i64) = c
            .query_row(
                "SELECT (SELECT count(*) FROM bodies), (SELECT count(*) FROM texts_docsize)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((bodies, texts), (s.content_totals().unwrap().0, bodies));
    };

    store(1, 201);
    assert_eq!(clean(), 1, "nothing was deleted");
    delete(1, 201);
    assert!(s.index_stale().unwrap());
    assert!(s.checkpoint().unwrap());
    let left = traces(&db);
    let whole = |k: &&Vec<u8>| k.len() >= 6 && k[1..].starts_with(b"qz");
    assert!(
        left.iter().filter(whole).count() > 3,
        "secure-delete alone leaves {left:?}"
    );
    let steps = clean();
    assert!(steps > 5, "in steps");
    sound();
    let bytes = std::fs::read(&db).unwrap();
    for k in left.iter().filter(whole) {
        assert!(!bytes.windows(k.len() - 1).any(|w| w == &k[1..]), "{k:?}");
    }
    assert_eq!(clean(), 1, "done until the next delete");

    // A delete halfway through is caught up with. There is twice as much to merge now, so as
    // many steps as before are about half: pages already merged, for good if it didn't begin
    // again, have keys of the words deleted then.
    store(201, 401);
    assert!(!s.index_stale().unwrap());
    delete(201, 301);
    for _ in 0..steps {
        assert_eq!(s.clean_index(16).unwrap(), Cleaning::More);
    }
    delete(301, 401);
    assert!(!traces(&db).is_empty());
    assert!(clean() > steps);
    sound();

    // An index of one segment, which FTS5's merge alone leaves as it is, and a crash
    // halfway.
    s.put_text(500, &id, "text", 1, &Words(9).text("qz", 0x5000))
        .unwrap();
    s.put_text(501, &id, "text", 1, "short lived").unwrap();
    s.delete_text(501).unwrap();
    clean();
    let c = rusqlite::Connection::open(&db).unwrap();
    let segments: i64 = c
        .query_row("SELECT count(DISTINCT segid) FROM texts_idx", [], |r| r.get(0))
        .unwrap();
    assert_eq!(segments, 1);
    s.delete_text(500).unwrap();
    leaves_traces(!traces(&db).is_empty());
    assert_eq!(s.clean_index(1).unwrap(), Cleaning::More);
    s.detach_content().unwrap();
    s.attach_content(&db).unwrap();
    assert!(s.index_stale().unwrap());
    clean();
    sound();
    assert_eq!(s.content_totals().unwrap().0, 360);
}

/// Texts stored between steps, each a new segment of the index, don't make the merge begin
/// again: it ends as soon as alone and leaves no trace.
#[test]
fn texts_stored_between_its_steps_dont_disturb_a_clean_up() {
    let t = TempDir::new();
    let db = t.path("content.sqlite");
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    files(&t.path("index.sqlite"), 11_000);
    s.attach_content(&db).unwrap();
    let id = Identity::default();
    let mut words = Words(3);
    s.begin().unwrap();
    for i in 1..200 {
        let (start, han) = if i % 10 == 0 {
            ("qz", 0x5000)
        } else {
            ("a", 0x6000)
        };
        s.put_text(i, &id, "text", 1, &words.text(start, han)).unwrap();
    }
    s.commit().unwrap();
    s.delete_text(1).unwrap();
    let alone = (1..10_000)
        .find(|_| s.clean_index(16).unwrap() != Cleaning::More)
        .unwrap();
    for i in (10..200).step_by(10) {
        s.delete_text(i).unwrap();
    }
    leaves_traces(!traces(&db).is_empty());
    let mut steps = 1;
    let ended = loop {
        match s.clean_index(16).unwrap() {
            Cleaning::More => steps += 1,
            ended => break ended,
        }
        assert!(
            steps < 2 * alone,
            "no end after {steps} steps, {alone} undisturbed"
        );
        s.put_text(1000 + steps as i64, &id, "text", 1, "one more")
            .unwrap();
    };
    assert_eq!(ended, Cleaning::Clean);
    assert!(s.checkpoint().unwrap());
    assert_eq!(traces(&db), Vec::<Vec<u8>>::new());
    let c = rusqlite::Connection::open(&db).unwrap();
    c.execute("INSERT INTO texts(texts) VALUES ('integrity-check')", [])
        .unwrap();
}
