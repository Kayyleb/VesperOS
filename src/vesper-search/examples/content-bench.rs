//! content-bench: measures the content index (step 1a of the content-search plan) on a
//! generated corpus. Not a test: `tools/content-bench.sh` runs it, in release mode.
//!
//!     content-bench DIR [--docs N] [--prefix N] [--seed N]
//!
//! DIR must be an empty folder only the user can write to; the indexes are made there
//! and left for inspection (the wrapper deletes them). Documents are generated, never
//! read from disk: prose in English, French, German, Spanish, Russian, Greek, Hindi,
//! Chinese, Japanese and Thai, from per-language vocabularies with Zipf-distributed
//! word frequencies, sizes log-uniform from 1 KiB to 1 MiB. Prints the index size per
//! MiB of text and query times (median and p95, warm cache) as Markdown.

use std::collections::HashSet;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use vesper_search::content::{self, Budget, Identity};
use vesper_search::query::parse;
use vesper_search::store::{self, Stat, Store};

// ---- A small deterministic PRNG (splitmix64) ----

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Rng {
        Rng(seed)
    }
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    fn unit(&mut self) -> f64 {
        (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }
}

// ---- Languages ----

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Script {
    Spaced,
    /// Words written without spaces between them (Chinese, Japanese, Thai).
    Joined,
}

struct Lang {
    name: &'static str,
    /// Share of documents, in percent.
    share: u32,
    script: Script,
    /// Ranked vocabulary: index 0 is the most frequent word.
    vocab: Vec<String>,
    /// Cumulative Zipf weights over `vocab`.
    cdf: Vec<f64>,
    end: &'static str,
}

impl Lang {
    fn word(&self, rng: &mut Rng) -> &str {
        let x = rng.unit() * self.cdf[self.cdf.len() - 1];
        let i = self.cdf.partition_point(|&c| c < x).min(self.vocab.len() - 1);
        &self.vocab[i]
    }
}

fn zipf_cdf(n: usize, s: f64) -> Vec<f64> {
    let mut acc = 0.0;
    (1..=n)
        .map(|r| {
            acc += 1.0 / (r as f64).powf(s);
            acc
        })
        .collect()
}

/// `n` distinct words made of 1 to 6 syllables, shorter words ranked first (as in
/// real text, where frequent words are short).
fn syllable_vocab(rng: &mut Rng, n: usize, onsets: &[&str], nuclei: &[&str], codas: &[&str]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut words = Vec::with_capacity(n);
    while words.len() < n {
        let k = 1 + rng.below(6);
        let mut w = String::new();
        for _ in 0..k {
            w.push_str(onsets[rng.below(onsets.len())]);
            w.push_str(nuclei[rng.below(nuclei.len())]);
            if rng.below(3) == 0 {
                w.push_str(codas[rng.below(codas.len())]);
            }
        }
        if seen.insert(w.clone()) {
            words.push(w);
        }
    }
    words.sort_by_key(|w| w.chars().count());
    words
}

/// Characters from `ranges`, in a random order: a ranked "vocabulary" of single
/// characters (Han), for scripts whose tokens are characters.
fn char_vocab(rng: &mut Rng, ranges: &[(u32, u32)], n: usize) -> Vec<String> {
    let mut all: Vec<char> = ranges
        .iter()
        .flat_map(|&(a, b)| (a..=b).filter_map(char::from_u32))
        .collect();
    for i in (1..all.len()).rev() {
        all.swap(i, rng.below(i + 1));
    }
    all.truncate(n);
    all.into_iter().map(String::from).collect()
}

fn languages(rng: &mut Rng) -> Vec<Lang> {
    let latin_on = [
        "b", "c", "d", "f", "g", "h", "j", "k", "l", "m", "n", "p", "r", "s", "t", "v", "w", "st", "tr",
        "pl", "ch", "th", "br", "gr",
    ];
    let latin_nu = ["a", "e", "i", "o", "u", "ea", "ou", "ai", "y", "ie"];
    let latin_co = ["n", "r", "s", "t", "l", "m", "nd", "st", "ng", "ck"];
    let fr_nu = [
        "a", "e", "é", "è", "i", "o", "u", "ou", "ai", "ê", "à", "eau", "oi",
    ];
    let de_nu = ["a", "e", "i", "o", "u", "ä", "ö", "ü", "ei", "au", "ie"];
    let de_co = ["n", "r", "s", "t", "ß", "ch", "ng", "st", "tz", "ck"];
    let es_nu = ["a", "e", "i", "o", "u", "á", "é", "í", "ó", "ú", "ue", "ie"];
    let es_co = ["n", "r", "s", "l", "ñ", "d", "z"];
    let ru_on = [
        "б", "в", "г", "д", "ж", "з", "к", "л", "м", "н", "п", "р", "с", "т", "ф", "х", "ч", "ш", "ст", "пр",
    ];
    let ru_nu = ["а", "е", "и", "о", "у", "ы", "я", "ю", "ё"];
    let ru_co = ["н", "р", "с", "т", "л", "й", "ть", "в", "м"];
    let el_on = [
        "β", "γ", "δ", "θ", "κ", "λ", "μ", "ν", "π", "ρ", "σ", "τ", "φ", "χ", "στ", "πρ",
    ];
    let el_nu = [
        "α", "ε", "ι", "ο", "υ", "η", "ω", "ά", "έ", "ί", "ό", "ή", "ώ", "ου", "αι",
    ];
    let el_co = ["ς", "ν", "ρ", "σ"];
    let hi_on = [
        "क",
        "ख",
        "ग",
        "च",
        "ज",
        "ट",
        "ड",
        "त",
        "द",
        "न",
        "प",
        "ब",
        "म",
        "य",
        "र",
        "ल",
        "व",
        "स",
        "ह",
        "क्ष",
        "प्र",
        "स्त",
    ];
    let hi_nu = ["", "ा", "ि", "ी", "ु", "ू", "े", "ै", "ो", "ं"];
    let hi_co = ["", "्", "ं", "ः"];
    let th_on = [
        "ก", "ข", "ค", "ง", "จ", "ช", "ด", "ต", "ท", "น", "บ", "ป", "พ", "ม", "ย", "ร", "ล", "ว", "ส", "ห",
        "อ",
    ];
    let th_nu = ["ะ", "า", "ิ", "ี", "ุ", "ู", "ั", "เ", "แ", "โ", "ไ", "ำ", ""];
    let th_co = ["น", "ม", "ง", "ก", "ด", "บ", "่", "้"];
    let hira = [
        "あ", "い", "う", "え", "お", "か", "き", "く", "け", "こ", "さ", "し", "す", "た", "ち", "つ", "て",
        "と", "な", "に", "の", "は", "ま", "も", "や", "よ", "ら", "り", "る", "れ", "を", "ん", "が", "で",
    ];
    let kata = [
        "ア", "イ", "カ", "キ", "ク", "サ", "シ", "ス", "タ", "テ", "ト", "ナ", "ニ", "マ", "ミ", "ラ", "リ",
        "ル", "レ", "ロ", "ン", "ー",
    ];
    let han = char_vocab(rng, &[(0x4E00, 0x9FA5)], 3500);
    let mk = |name, share, script, vocab: Vec<String>, end| {
        let cdf = zipf_cdf(vocab.len(), 1.07);
        Lang {
            name,
            share,
            script,
            vocab,
            cdf,
            end,
        }
    };
    let big = 120_000;
    let mut ja_vocab: Vec<String> = Vec::new();
    // Japanese: kana particles and kanji words of 1 to 3 characters.
    ja_vocab.extend(hira.iter().map(|s| s.to_string()));
    let mut seen = HashSet::new();
    while ja_vocab.len() < 20_000 {
        let w: String = match rng.below(4) {
            0 => (0..2 + rng.below(4))
                .map(|_| kata[rng.below(kata.len())])
                .collect(),
            1 => (0..2 + rng.below(2))
                .map(|_| hira[rng.below(hira.len())])
                .collect(),
            _ => (0..1 + rng.below(3))
                .map(|_| han[rng.below(2000)].as_str())
                .collect(),
        };
        if seen.insert(w.clone()) {
            ja_vocab.push(w);
        }
    }
    vec![
        mk(
            "English",
            35,
            Script::Spaced,
            syllable_vocab(rng, big, &latin_on, &latin_nu, &latin_co),
            ".",
        ),
        mk(
            "French",
            8,
            Script::Spaced,
            syllable_vocab(rng, big, &latin_on, &fr_nu, &latin_co),
            ".",
        ),
        mk(
            "German",
            8,
            Script::Spaced,
            syllable_vocab(rng, big, &latin_on, &de_nu, &de_co),
            ".",
        ),
        mk(
            "Spanish",
            7,
            Script::Spaced,
            syllable_vocab(rng, big, &latin_on, &es_nu, &es_co),
            ".",
        ),
        mk(
            "Russian",
            10,
            Script::Spaced,
            syllable_vocab(rng, big, &ru_on, &ru_nu, &ru_co),
            ".",
        ),
        mk(
            "Greek",
            4,
            Script::Spaced,
            syllable_vocab(rng, big, &el_on, &el_nu, &el_co),
            ".",
        ),
        mk(
            "Hindi",
            5,
            Script::Spaced,
            syllable_vocab(rng, big, &hi_on, &hi_nu, &hi_co),
            "।",
        ),
        mk("Chinese", 12, Script::Joined, han.clone(), "。"),
        mk("Japanese", 6, Script::Joined, ja_vocab, "。"),
        mk(
            "Thai",
            5,
            Script::Joined,
            syllable_vocab(rng, 40_000, &th_on, &th_nu, &th_co),
            " ",
        ),
    ]
}

/// One generated document: its language and text of about `size` bytes.
fn document(langs: &[Lang], seed: u64, i: usize, planted: &[(usize, &str)]) -> (usize, String) {
    let mut rng = Rng::new(seed ^ (i as u64).wrapping_mul(0xA24B_AED4_963E_E407));
    let mut pick = rng.below(100) as u32;
    let lang = langs
        .iter()
        .position(|l| {
            if pick < l.share {
                true
            } else {
                pick -= l.share;
                false
            }
        })
        .unwrap_or(0);
    let l = &langs[lang];
    // Log-uniform from 1 KiB to 1 MiB.
    let size = (1024.0 * 1024f64.powf(rng.unit())) as usize;
    let mut text = String::with_capacity(size + 64);
    let half = size / 2;
    let mut planted_done = false;
    while text.len() < size {
        let words = 8 + rng.below(14);
        for w in 0..words {
            let word = l.word(&mut rng);
            if l.script == Script::Spaced {
                if w > 0 {
                    text.push(' ');
                }
                if w == 0 {
                    let mut cs = word.chars();
                    if let Some(c) = cs.next() {
                        text.extend(c.to_uppercase());
                        text.push_str(cs.as_str());
                    }
                    continue;
                }
            } else if rng.below(12) == 0 {
                text.push(if l.name == "Thai" { ' ' } else { '、' });
            }
            text.push_str(word);
        }
        text.push_str(l.end);
        text.push(if rng.below(6) == 0 { '\n' } else { ' ' });
        if !planted_done && text.len() >= half {
            for (_, w) in planted.iter().filter(|(d, _)| *d == i) {
                text.push_str(w);
                text.push(' ');
            }
            planted_done = true;
        }
    }
    (lang, text)
}

// ---- Measuring ----

fn percentile(sorted: &[Duration], p: f64) -> Duration {
    if sorted.is_empty() {
        return Duration::ZERO;
    }
    let i = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[i]
}

fn ms(d: Duration) -> String {
    format!("{:.2}", d.as_secs_f64() * 1000.0)
}

struct Row {
    class: String,
    queries: usize,
    matches: String,
    full: (Duration, Duration),
    budget: (Duration, Duration),
    fallback: usize,
}

/// What `lstat` would say about document `i`, of `bytes` bytes.
fn stat(i: usize, bytes: usize) -> Stat {
    Stat {
        dev: 1,
        is_dir: false,
        size: bytes as i64,
        mtime: 1_700_000_000 + i as i64,
        ino: 1000 + i as u64,
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let dir = PathBuf::from(
        args.get(1)
            .expect("usage: content-bench DIR [--docs N] [--prefix N] [--seed N]"),
    );
    let opt = |name: &str| {
        args.iter()
            .position(|a| a == name)
            .and_then(|i| args.get(i + 1))
            .map(|v| v.parse::<u64>().expect("a number"))
    };
    let docs = opt("--docs").unwrap_or(10_000) as usize;
    let prefix = opt("--prefix").map(|n| n as u32);
    let seed = opt("--seed").unwrap_or(20_261_221);

    let mut rng = Rng::new(seed);
    let t0 = Instant::now();
    let langs = languages(&mut rng);
    eprintln!("vocabularies: {:.1} s", t0.elapsed().as_secs_f64());

    // Rare words: each planted in 3 documents; absent words: in none.
    let rare: Vec<String> = (0..20).map(|i| format!("zorblex{i}quand")).collect();
    let mut planted: Vec<(usize, &str)> = Vec::new();
    for w in &rare {
        for _ in 0..3 {
            planted.push((rng.below(docs), w.as_str()));
        }
    }

    let names_db = dir.join("index.sqlite");
    let content_db = dir.join("content.sqlite");
    let s = Store::open(&names_db).expect("names index");
    s.attach_content_with(&content_db, prefix).expect("content index");
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/bench"), g).unwrap();

    let t0 = Instant::now();
    let mut text_bytes: u64 = 0;
    let mut sizes: Vec<(usize, usize, usize)> = Vec::with_capacity(docs); // (doc, lang, bytes)
    let mut ids = Vec::with_capacity(docs);
    let mut index_time = Duration::ZERO;
    s.begin().unwrap();
    for i in 0..docs {
        let (lang, text) = document(&langs, seed, i, &planted);
        text_bytes += text.len() as u64;
        sizes.push((i, lang, text.len()));
        let st = stat(i, text.len());
        let id = s
            .put(root, format!("doc{i:05}.txt").as_bytes(), &st, g)
            .unwrap()
            .id;
        ids.push(id);
        let identity = Identity {
            dev: 1,
            ino: st.ino,
            size: st.size,
            mtime_ns: st.mtime * 1_000_000_000,
            ctime_ns: 0,
        };
        let t = Instant::now();
        s.put_text(id, &identity, "text", 1, &text).unwrap();
        index_time += t.elapsed();
        if i % 50 == 49 {
            s.commit().unwrap();
            s.begin().unwrap();
        }
        if i % 1000 == 999 {
            eprintln!(
                "{} documents, {:.0} MiB, {:.0} s",
                i + 1,
                text_bytes as f64 / 1048576.0,
                t0.elapsed().as_secs_f64()
            );
        }
    }
    s.commit().unwrap();
    s.checkpoint().unwrap();
    let total_time = t0.elapsed();
    let mib = text_bytes as f64 / 1048576.0;
    let (_, stored) = s.content_totals().unwrap();
    let file = std::fs::metadata(&content_db).unwrap().len() as f64;
    open_raw(&dir);

    let mut out = String::new();
    writeln!(
        out,
        "### prefix index: {}",
        prefix.map_or("none".to_string(), |n| format!("prefix='{n}'"))
    )
    .unwrap();
    writeln!(out).unwrap();
    writeln!(
        out,
        "{docs} documents, {mib:.0} MiB of text ({:.0} MiB after normalisation); indexed in {:.0} s \
         ({:.0} s in put_text, {:.1} MiB/s)",
        stored as f64 / 1048576.0,
        total_time.as_secs_f64(),
        index_time.as_secs_f64(),
        mib / index_time.as_secs_f64()
    )
    .unwrap();
    let mut by_lang = vec![0u64; langs.len()];
    for &(_, l, b) in &sizes {
        by_lang[l] += b as u64;
    }
    let mix: Vec<String> = langs
        .iter()
        .zip(&by_lang)
        .map(|(l, b)| format!("{} {:.0}%", l.name, *b as f64 * 100.0 / text_bytes as f64))
        .collect();
    writeln!(out, "Text by language: {}", mix.join(", ")).unwrap();
    writeln!(out).unwrap();
    writeln!(out, "| Part | MiB | MiB per MiB of text |").unwrap();
    writeln!(out, "|---|---|---|").unwrap();
    writeln!(
        out,
        "| content.sqlite, whole file | {:.0} | {:.2} |",
        file / 1048576.0,
        file / 1048576.0 / mib
    )
    .unwrap();
    if let Ok(mut st) = s_conn_dbstat(&s) {
        for (name, bytes) in st.drain(..) {
            writeln!(
                out,
                "| {name} | {:.0} | {:.2} |",
                bytes as f64 / 1048576.0,
                bytes as f64 / 1048576.0 / mib
            )
            .unwrap();
        }
    } else {
        writeln!(out, "| (dbstat not available) | | |").unwrap();
    }
    writeln!(out).unwrap();

    // ---- Queries ----
    let en = &langs[0];
    let fr = &langs[1];
    let ru = &langs[4];
    let zh = &langs[7];
    // The most frequent words of exactly 3 characters and of 5 or more, searched as
    // typed: both are prefixes (`PREFIX_MIN`).
    let top = |l: &Lang, len: &dyn Fn(usize) -> bool, n: usize| -> Vec<String> {
        l.vocab
            .iter()
            .filter(|w| len(w.chars().count()))
            .take(n)
            .cloned()
            .collect()
    };
    let mut common = top(en, &|n| n == 3, 3);
    common.extend(top(fr, &|n| n == 3, 1));
    common.extend(top(ru, &|n| n == 3, 1));
    let mut common_long = top(en, &|n| n >= 5, 3);
    common_long.extend(top(ru, &|n| n >= 5, 2));
    let absent: Vec<String> = vec!["qqxjvz".into(), "zzyzxq".into(), "ъъщщж".into(), "xqvbnmk".into()];
    let prefix4: Vec<String> = [10usize, 50, 200, 1000, 5000]
        .iter()
        .filter_map(|&r| {
            let w = &en.vocab[r];
            (w.chars().count() >= 5).then(|| w.chars().take(4).collect())
        })
        .collect();
    let prefix3: Vec<String> = ["sta", "bre", "tri", "gro", "pla"]
        .iter()
        .map(|s| s.to_string())
        .collect();
    let two: Vec<String> = [(20usize, 300usize), (50, 800), (100, 2000), (500, 5000)]
        .iter()
        .map(|&(a, b)| format!("{} {}", en.vocab[a], en.vocab[b]))
        .collect();
    // CJK phrases: taken from a generated Chinese document, so they exist.
    let zh_doc = (0..docs)
        .find(|&i| sizes[i].1 == 7 && sizes[i].2 > 20_000)
        .unwrap_or(0);
    let (_, zh_text) = document(&langs, seed, zh_doc, &planted);
    let han_chars: Vec<char> = zh_text
        .chars()
        .filter(|c| ('\u{4E00}'..='\u{9FFF}').contains(c))
        .collect();
    let cjk2: Vec<String> = (0..5)
        .map(|k| han_chars[100 + k * 97..102 + k * 97].iter().collect())
        .collect();
    let cjk4: Vec<String> = (0..5)
        .map(|k| han_chars[200 + k * 89..204 + k * 89].iter().collect())
        .collect();
    let cjk_common = vec![format!("{}{}", zh.vocab[0], zh.vocab[1]), zh.vocab[0].repeat(2)];

    let classes: Vec<(&str, Vec<String>, bool)> = vec![
        (
            "common word, 3 characters (as typed: a prefix)",
            common.clone(),
            false,
        ),
        (
            "common word, 5+ characters (as typed: a prefix)",
            common_long.clone(),
            false,
        ),
        ("rare word (3 documents)", rare[..5].to_vec(), false),
        ("absent word", absent, false),
        ("3-character prefix (raw `\"abc\" *`)", prefix3, true),
        ("4-character prefix (last word)", prefix4, false),
        ("two words", two, false),
        ("CJK phrase, 2 characters", cjk2.clone(), false),
        ("CJK phrase, 4 characters", cjk4, false),
        ("CJK phrase, 2 common characters", cjk_common, false),
    ];
    let reps = 11;
    let mut rows = Vec::new();
    for (class, queries, raw_prefix) in &classes {
        let mut full = Vec::new();
        let mut budget = Vec::new();
        let mut fallback = 0;
        let mut counts = Vec::new();
        for q in queries {
            let expr = if *raw_prefix {
                format!("\"{q}\" *")
            } else {
                content::match_expr(q).unwrap_or_default()
            };
            counts.push(count(&s, &expr));
            for r in 0..reps {
                // Unlimited: the whole ranked read (what a 15 ms budget cuts short).
                let t = Instant::now();
                let n = if *raw_prefix {
                    ranked_raw(&s, &expr)
                } else {
                    content::search_content(&s, &parse(q), 20, &|_| true, Budget::unlimited())
                        .unwrap()
                        .hits
                        .len()
                };
                let d = t.elapsed();
                // With the plan's budgets: ranked until 15 ms, rowid order until 30 ms.
                let t = Instant::now();
                let found = if *raw_prefix {
                    None
                } else {
                    Some(
                        content::search_content(
                            &s,
                            &parse(q),
                            20,
                            &|_| true,
                            Budget::from_now(Duration::from_millis(15), Duration::from_millis(30)),
                        )
                        .unwrap(),
                    )
                };
                let b = t.elapsed();
                if r > 0 {
                    // The first run warms the cache.
                    full.push(d);
                    if let Some(f) = found {
                        budget.push(b);
                        if !f.ranked {
                            fallback += 1;
                        }
                    }
                }
                let _ = n;
            }
        }
        full.sort();
        budget.sort();
        counts.sort();
        rows.push(Row {
            class: class.to_string(),
            queries: queries.len(),
            matches: format!(
                "{} to {}",
                counts.first().copied().unwrap_or(0),
                counts.last().copied().unwrap_or(0)
            ),
            full: (percentile(&full, 0.5), percentile(&full, 0.95)),
            budget: (percentile(&budget, 0.5), percentile(&budget, 0.95)),
            fallback: if budget.is_empty() {
                usize::MAX
            } else {
                fallback * 100 / budget.len()
            },
        });
    }
    writeln!(
        out,
        "| Query | Queries | Matching documents | Ranked, no limit: median / p95 ms | With 15/30 ms budget: median / p95 ms | Fell back to rowid order |"
    )
    .unwrap();
    writeln!(out, "|---|---|---|---|---|---|").unwrap();
    for r in &rows {
        let budget = if r.fallback == usize::MAX {
            ("-".to_string(), "-".to_string(), "-".to_string())
        } else {
            (ms(r.budget.0), ms(r.budget.1), format!("{}%", r.fallback))
        };
        writeln!(
            out,
            "| {} | {} | {} | {} / {} | {} / {} | {} |",
            r.class,
            r.queries,
            r.matches,
            ms(r.full.0),
            ms(r.full.1),
            budget.0,
            budget.1,
            budget.2
        )
        .unwrap();
    }
    writeln!(out).unwrap();

    // ---- Snippets on the largest documents: FTS5's snippet() and highlight(), and
    // the scan `content::snippets` does ----
    let mut big: Vec<&(usize, usize, usize)> = sizes.iter().filter(|(_, _, b)| *b >= 900 * 1024).collect();
    big.sort_by_key(|(_, _, b)| std::cmp::Reverse(*b));
    writeln!(
        out,
        "| Snippet of a 0.9 to 1 MiB document | Samples | FTS5 snippet(): median / p95 ms | FTS5 highlight(): median / p95 ms | content::snippets (scan): median / p95 ms |"
    )
    .unwrap();
    writeln!(out, "|---|---|---|---|---|").unwrap();
    for (label, rank) in [
        ("frequent word (rank 3)", 2usize),
        ("less frequent word (rank 2000)", 2000),
    ] {
        let (mut fts, mut hl, mut scan) = (Vec::new(), Vec::new(), Vec::new());
        for (k, &&(i, lang, _)) in big.iter().take(30).enumerate() {
            let l = &langs[lang];
            let word = &l.vocab[rank];
            let query = format!("{word} {word}");
            let Some(expr) = content::match_expr(&query) else {
                continue;
            };
            if count_in(&expr, ids[i]) == 0 {
                continue;
            }
            let hit = vesper_search::search::Hit {
                id: ids[i],
                path: PathBuf::from("/bench/x"),
                is_dir: false,
                mtime: 0,
                size: 0,
                tier: content::CONTENT_TIER,
            };
            let mut shown = content::merge(Vec::new(), &[hit], 20);
            let far = Instant::now() + Duration::from_secs(600);
            content::snippets(&s, &query, &mut shown, far).unwrap();
            let t = Instant::now();
            content::snippets(&s, &query, &mut shown, far).unwrap();
            scan.push(t.elapsed());
            // FTS5's own functions cost seconds on these: only the first 10.
            if k < 10 {
                fts.push(time_aux(
                    &expr,
                    ids[i],
                    "snippet(texts, 0, char(2), char(3), char(1), 24)",
                ));
                hl.push(time_aux(&expr, ids[i], "highlight(texts, 0, char(2), char(3))"));
            }
        }
        for v in [&mut fts, &mut hl, &mut scan] {
            v.sort();
        }
        writeln!(
            out,
            "| {label} | {} ({} for FTS5) | {} / {} | {} / {} | {} / {} |",
            scan.len(),
            fts.len(),
            ms(percentile(&fts, 0.5)),
            ms(percentile(&fts, 0.95)),
            ms(percentile(&hl, 0.5)),
            ms(percentile(&hl, 0.95)),
            ms(percentile(&scan, 0.5)),
            ms(percentile(&scan, 0.95))
        )
        .unwrap();
    }
    writeln!(out).unwrap();

    // ---- A Match-like pass: search within budget, merge, snippets until 30 ms ----
    let mut whole = Vec::new();
    let mut with_snippet = Vec::new();
    for q in common.iter().chain(&rare[..5]).chain(&cjk2) {
        for r in 0..reps {
            let start = Instant::now();
            let budget = Budget {
                ranked: start + Duration::from_millis(15),
                until: start + Duration::from_millis(30),
            };
            let found = content::search_content(&s, &parse(q), 20, &|_| true, budget).unwrap();
            let mut shown = content::merge(Vec::new(), &found.hits, content::RESULTS);
            content::snippets(&s, q, &mut shown, budget.until).unwrap();
            let d = start.elapsed();
            if r > 0 {
                whole.push(d);
                let n = shown.iter().filter(|x| x.snippet.is_some()).count();
                with_snippet.push((n, shown.len()));
            }
        }
    }
    whole.sort();
    let snipped: usize = with_snippet.iter().map(|x| x.0).sum();
    let shown: usize = with_snippet.iter().map(|x| x.1).sum();
    writeln!(
        out,
        "Content search plus snippets within 30 ms (common, rare, CJK queries): median {} ms, p95 {} ms; \
         {snipped} of {shown} content results got a snippet.",
        ms(percentile(&whole, 0.5)),
        ms(percentile(&whole, 0.95))
    )
    .unwrap();
    drop(s);
    RAW.with(|c| c.take());
    writeln!(out).unwrap();
    rekey(&mut out, &dir, prefix, &sizes);
    println!("{out}");
}

/// Times `rekey_content` after a names rebuild that gives every document another id:
/// first with all of them there, then with one in ten gone (deleted with its text).
fn rekey(out: &mut String, dir: &Path, prefix: Option<u32>, sizes: &[(usize, usize, usize)]) {
    let names_db = dir.join("index.sqlite");
    writeln!(out, "| Re-key | Kept | Dropped | ms | WAL after it, MiB |").unwrap();
    writeln!(out, "|---|---|---|---|---|").unwrap();
    for (label, gone) in [("every document there", 0), ("one in ten gone", 10)] {
        store::delete_index(&names_db, store::APPLICATION_ID).unwrap();
        let s = Store::open(&names_db).unwrap();
        let g = s.begin_crawl().unwrap();
        s.begin().unwrap();
        let root = s.upsert_root(Path::new("/bench"), g).unwrap();
        for &(i, _, bytes) in sizes.iter().rev() {
            if gone == 0 || i % gone != 0 {
                s.put(root, format!("doc{i:05}.txt").as_bytes(), &stat(i, bytes), g)
                    .unwrap();
            }
        }
        s.commit().unwrap();
        s.attach_content_with(&dir.join("content.sqlite"), prefix)
            .unwrap();
        let t = Instant::now();
        let r = s.rekey_content().unwrap();
        let d = t.elapsed();
        let wal = std::fs::metadata(dir.join("content.sqlite-wal")).map_or(0, |m| m.len());
        writeln!(
            out,
            "| {label} | {} | {} | {:.1} | {:.1} |",
            r.kept,
            r.dropped,
            d.as_secs_f64() * 1000.0,
            wal as f64 / 1048576.0
        )
        .unwrap();
        s.checkpoint().unwrap();
    }
}

/// The id of entry `?2`'s text.
const TEXT_ID: &str = "(SELECT id FROM content.docs WHERE entry = ?2)";

/// Whether document `id` matches `expr` (1 or 0).
fn count_in(expr: &str, id: i64) -> i64 {
    with_raw(|c| {
        let sql = format!("SELECT count(*) FROM content.texts WHERE texts MATCH ?1 AND rowid = {TEXT_ID}");
        c.query_row(&sql, rusqlite::params![expr, id], |r| r.get(0))
            .unwrap_or(0)
    })
}

/// The time of one FTS5 auxiliary function call (`snippet()`, `highlight()`) on one
/// document, warm.
fn time_aux(expr: &str, id: i64, call: &str) -> Duration {
    with_raw(|c| {
        let sql = format!("SELECT {call} FROM content.texts WHERE texts MATCH ?1 AND rowid = {TEXT_ID}");
        let run = || {
            c.query_row(&sql, rusqlite::params![expr, id], |r| r.get::<_, String>(0))
                .map(|s| s.len())
                .unwrap_or(0)
        };
        run();
        let t = Instant::now();
        run();
        t.elapsed()
    })
}

/// Matching documents for an FTS5 expression.
fn count(s: &Store, expr: &str) -> i64 {
    s_count(s, expr).unwrap_or(-1)
}

fn s_count(_s: &Store, expr: &str) -> rusqlite::Result<i64> {
    with_raw(|c| {
        c.query_row(
            "SELECT count(*) FROM content.texts WHERE texts MATCH ?1",
            [expr],
            |r| r.get(0),
        )
    })
}

/// The ranked read for a raw expression (prefixes shorter than the query builder
/// makes), as `search_content` runs it: the first 20 by rank.
fn ranked_raw(_s: &Store, expr: &str) -> usize {
    with_raw(|conn| {
        let mut st = conn
            .prepare_cached("SELECT rowid FROM content.texts WHERE texts MATCH ?1 ORDER BY rank LIMIT 20")
            .unwrap();
        st.query_map([expr], |r| r.get::<_, i64>(0)).unwrap().count()
    })
}

fn s_conn_dbstat(_s: &Store) -> rusqlite::Result<Vec<(String, i64)>> {
    with_raw(|conn| {
        let mut st = conn.prepare(
            "SELECT name, sum(pgsize) FROM dbstat('content') GROUP BY name ORDER BY sum(pgsize) DESC",
        )?;
        let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        rows.collect()
    })
}

thread_local! {
    /// A second, read-only connection with both indexes, for counts and sizes.
    static RAW: std::cell::RefCell<Option<rusqlite::Connection>> = const { std::cell::RefCell::new(None) };
}

fn open_raw(dir: &Path) {
    let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = rusqlite::Connection::open_with_flags(dir.join("index.sqlite"), flags).unwrap();
    let content = dir.join("content.sqlite");
    conn.execute("ATTACH DATABASE ?1 AS content", [content.to_str().unwrap()])
        .unwrap();
    RAW.with(|c| c.replace(Some(conn)));
}

fn with_raw<T>(f: impl FnOnce(&rusqlite::Connection) -> T) -> T {
    RAW.with(|c| f(c.borrow().as_ref().expect("open_raw first")))
}
