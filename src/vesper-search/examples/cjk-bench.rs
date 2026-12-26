//! cjk-bench.rs
//!
//! cjk-bench: compares ways to index Chinese, Japanese, Thai and Korean text in FTS5
//! (`docs/benchmarks/content-search-cjk-results.md`). Not a test:
//!
//!     cargo run --release --example cjk-bench -- DIR [--docs N]
//!
//! DIR must be an empty folder; the databases stay there. N is the size of the whole
//! corpus `content-bench` makes (default 10,000); only the documents in these languages
//! are made here (27% of N), sizes log-uniform from 1 KiB to 1 MiB. Each method gets a
//! contentless FTS5 table, so the sizes are the index's alone.
//!
//! - `chars`: each letter a token, a query a phrase of them (schema 1's way; Korean
//!   words whole, as there).
//! - `pairs`, `triples`: overlapping groups of 2 or 3 letters, the text split before it
//!   reaches FTS5. A query shorter than a group is a prefix.
//! - `trigram`: FTS5's own trigram tokenizer (queries under 3 characters find nothing).
//!
//! Author: Kayyleb
//! Created: 2026-12-22
//! License: GPL-3.0-or-later

mod corpus;

use corpus::{Rng, Words};
use rusqlite::{Connection, params};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use unicode_normalization::char::is_combining_mark;

const TOKENIZE: &str = "unicode61 remove_diacritics 2 categories 'L* N* Co M*'";

#[derive(Clone, Copy, PartialEq)]
enum Method {
    Chars,
    Groups(usize),
    Trigram,
}

const METHODS: &[(&str, Method)] = &[
    ("chars", Method::Chars),
    ("pairs", Method::Groups(2)),
    ("triples", Method::Groups(3)),
    ("trigram", Method::Trigram),
];

fn hangul(c: char) -> bool {
    ('\u{AC00}'..='\u{D7A3}').contains(&c)
}

fn spaceless(c: char) -> bool {
    matches!(c, '\u{0E00}'..='\u{0E7F}' | '\u{3005}' | '\u{3041}'..='\u{30FF}' | '\u{3400}'..='\u{9FFF}')
}

/// The text (or query) as a method indexes it; for a query also whether it ends in a prefix.
fn prepare(text: &str, m: Method, query: bool) -> (String, bool) {
    let mut out = String::with_capacity(text.len() * 5 / 2);
    match m {
        Method::Trigram => return (text.to_string(), false),
        Method::Chars => {
            for c in text.chars() {
                if spaceless(c) && !is_combining_mark(c) {
                    out.push('\u{200B}');
                }
                out.push(c);
            }
            return (out, false);
        }
        Method::Groups(_) => {}
    }
    let Method::Groups(n) = m else { unreachable!() };
    let mut run: Vec<(usize, usize)> = Vec::new();
    let mut prefix = false;
    let mut flush = |run: &mut Vec<(usize, usize)>, out: &mut String, last: bool| {
        // A query needs only whole groups, or one short one as a prefix.
        let groups = if query && last {
            run.len().saturating_sub(n - 1).max(1).min(run.len())
        } else {
            run.len()
        };
        prefix = last && query && !run.is_empty() && run.len() < n;
        for i in 0..groups {
            let end = run[(i + n - 1).min(run.len() - 1)].1;
            out.push(' ');
            out.push_str(&text[run[i].0..end]);
        }
        if !run.is_empty() {
            out.push(' ');
        }
        run.clear();
    };
    for (i, c) in text.char_indices() {
        let end = i + c.len_utf8();
        if is_combining_mark(c) && !run.is_empty() {
            run.last_mut().unwrap().1 = end;
        } else if (spaceless(c) || hangul(c)) && c.is_alphanumeric() {
            run.push((i, end));
        } else {
            flush(&mut run, &mut out, false);
            out.push(c);
        }
    }
    flush(&mut run, &mut out, true);
    (out, prefix)
}

fn document(rng: &mut Rng, l: &Lang) -> String {
    let size = (1024.0 * 1024f64.powf(rng.unit())) as usize;
    let mut t = String::with_capacity(size + 100);
    while t.len() < size {
        for w in 0..8 + rng.below(14) {
            if l.name == "Korean" && w > 0 {
                t.push(' ');
            } else if rng.below(12) == 0 {
                t.push_str(if l.name == "Thai" { " " } else { "、" });
            }
            t.push_str(l.words.pick(rng));
        }
        t.push_str(if l.name == "Thai" || l.name == "Korean" {
            ". "
        } else {
            "。"
        });
        if rng.below(6) == 0 {
            t.push('\n');
        }
    }
    t
}

struct Lang {
    name: &'static str,
    /// Percent of the whole corpus's documents.
    share: usize,
    words: Words,
}

fn percentile(v: &mut [Duration], p: f64) -> f64 {
    v.sort();
    v.get(((v.len() as f64 - 1.0) * p).round() as usize)
        .map_or(0.0, |d| d.as_secs_f64() * 1000.0)
}

/// Rowids by rank until `ranked`, else newest first until `until`; None when neither ended
/// with something.
fn search(c: &Connection, table: &str, expr: &str, ranked: Duration, until: Duration) -> (Vec<i64>, bool) {
    let start = Instant::now();
    let run = |order: &str, limit: Duration| -> Option<Vec<i64>> {
        c.progress_handler(1000, Some(move || start.elapsed() >= limit))
            .unwrap();
        let mut out = Vec::new();
        let mut st = c
            .prepare_cached(&format!(
                "SELECT rowid FROM {table} WHERE {table} MATCH ?1 ORDER BY {order} LIMIT 20"
            ))
            .unwrap();
        let mut rows = st.query([expr]).unwrap();
        loop {
            match rows.next() {
                Ok(Some(r)) => out.push(r.get(0).unwrap()),
                Ok(None) => return Some(out),
                Err(_) if order == "rank" => return None,
                Err(_) => return Some(out),
            }
        }
    };
    let r = run("rank", ranked);
    let fell = r.is_none();
    let r = r.or_else(|| run("rowid DESC", until)).unwrap_or_default();
    c.progress_handler(1000, None::<fn() -> bool>).unwrap();
    (r, fell)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let dir = PathBuf::from(args.get(1).expect("usage: cjk-bench DIR [--docs N]"));
    let docs: usize = args
        .iter()
        .position(|a| a == "--docs")
        .map_or(10_000, |i| args[i + 1].parse().expect("a number"));
    let mut rng = Rng::new(20_261_222);
    let langs = [
        Lang {
            name: "Chinese",
            share: 12,
            words: corpus::chinese(&mut rng),
        },
        Lang {
            name: "Japanese",
            share: 6,
            words: corpus::japanese(&mut rng),
        },
        Lang {
            name: "Thai",
            share: 5,
            words: corpus::thai(&mut rng),
        },
        Lang {
            name: "Korean",
            share: 4,
            words: corpus::korean(&mut rng),
        },
    ];
    let mut texts: Vec<(usize, String)> = Vec::new();
    for i in 0..docs * 27 / 100 {
        let mut pick = i % 27;
        let l = langs
            .iter()
            .position(|l| {
                pick < l.share || {
                    pick -= l.share;
                    false
                }
            })
            .unwrap();
        texts.push((l, document(&mut rng, &langs[l])));
    }
    println!(
        "| Language | Documents | MiB | Most frequent 1 / 10 / 100 / 1,000 letters, % of all |\n|---|---|---|---|"
    );
    for (k, l) in langs.iter().enumerate() {
        let of: Vec<&str> = texts.iter().filter(|t| t.0 == k).map(|t| t.1.as_str()).collect();
        let mib = of.iter().map(|t| t.len()).sum::<usize>() as f64 / 1048576.0;
        let c = corpus::crowding(&of.concat());
        println!(
            "| {} | {} | {mib:.0} | {:.1} / {:.0} / {:.0} / {:.0} |",
            l.name,
            of.len(),
            c[0],
            c[1],
            c[2],
            c[3]
        );
    }

    let raw_sizes: Vec<f64> = (0..langs.len())
        .map(|k| {
            texts
                .iter()
                .filter(|t| t.0 == k)
                .map(|t| t.1.len())
                .sum::<usize>() as f64
        })
        .collect();
    let mut dbs: Vec<Connection> = Vec::new();
    println!(
        "\n| Method | Index, bytes per byte of text: {} | Indexing, MiB/s |\n|---|---|---|",
        langs.iter().map(|l| l.name).collect::<Vec<_>>().join(" / ")
    );
    for (name, m) in METHODS {
        let path = dir.join(format!("{name}.sqlite"));
        let c = open(&path);
        let mut sizes = Vec::new();
        let mut spent = Duration::ZERO;
        for (k, l) in langs.iter().enumerate() {
            let tok = if *m == Method::Trigram {
                "trigram"
            } else {
                TOKENIZE
            };
            // The names index's documents number in the thousands, so row ids do too.
            c.execute_batch(&format!(
                "CREATE VIRTUAL TABLE {} USING fts5(text, tokenize=\"{tok}\", content='', prefix='3');
                 INSERT INTO {}({}, rank) VALUES ('secure-delete', 1);",
                l.name, l.name, l.name
            ))
            .unwrap();
            let before = pages(&c);
            c.execute_batch("BEGIN").unwrap();
            for (n, (i, t)) in texts
                .iter()
                .enumerate()
                .filter(|(_, t)| t.0 == k)
                .map(|(i, t)| (i, t.1.as_str()))
                .enumerate()
            {
                let start = Instant::now();
                let p = prepare(t, *m, false).0;
                c.prepare_cached(&format!("INSERT INTO {}(rowid, text) VALUES (?1, ?2)", l.name))
                    .unwrap()
                    .execute(params![i as i64, p])
                    .unwrap();
                if n % 50 == 49 {
                    c.execute_batch("COMMIT; BEGIN").unwrap();
                }
                spent += start.elapsed();
            }
            c.execute_batch("COMMIT; PRAGMA wal_checkpoint(TRUNCATE)")
                .unwrap();
            sizes.push((pages(&c) - before) as f64 * 4096.0 / raw_sizes[k]);
        }
        println!(
            "| {name} | {} | {:.0} |",
            sizes
                .iter()
                .map(|s| format!("{s:.2}"))
                .collect::<Vec<_>>()
                .join(" / "),
            raw_sizes.iter().sum::<f64>() / 1048576.0 / spent.as_secs_f64()
        );
        dbs.push(c);
    }

    println!("\nQueries are pieces of random documents, so each has a match. Warm cache, 5 runs each.\n");
    println!(
        "| Language | Letters | Method | Ranked, no limit: median / p95 ms | Within 15/30 ms: median / p95 ms | Found within 30 ms | False matches |\n|---|---|---|---|---|---|---|"
    );
    let long = Duration::from_secs(60);
    for (k, l) in langs.iter().enumerate() {
        let mine: Vec<usize> = (0..texts.len()).filter(|&i| texts[i].0 == k).collect();
        for n in [1usize, 2, 3, 4, 6, 8] {
            let mut queries = Vec::new();
            for _ in 0..2000 {
                if queries.len() == 40 {
                    break;
                }
                let t = &texts[mine[rng.below(mine.len())]].1;
                if let Some(q) = corpus::piece(&mut rng, t, n) {
                    queries.push(q);
                }
            }
            if queries.is_empty() {
                continue;
            }
            for ((name, m), c) in METHODS.iter().zip(&dbs) {
                let (mut full, mut cut, mut found, mut wrong) = (Vec::new(), Vec::new(), 0, 0);
                let mut runs = 0;
                for q in &queries {
                    let (p, prefix) = prepare(q, *m, true);
                    let expr = format!("\"{}\"{}", p.trim(), if prefix { " *" } else { "" });
                    for r in 0..6 {
                        let start = Instant::now();
                        let all = search(c, l.name, &expr, long, long).0;
                        let took = start.elapsed();
                        let start = Instant::now();
                        let some = search(
                            c,
                            l.name,
                            &expr,
                            Duration::from_millis(15),
                            Duration::from_millis(30),
                        )
                        .0;
                        if r > 0 {
                            cut.push(start.elapsed());
                            full.push(took);
                            runs += 1;
                            found += usize::from(!some.is_empty());
                        } else {
                            wrong += all
                                .iter()
                                .filter(|&&i| !texts[i as usize].1.contains(q.as_str()))
                                .count();
                        }
                    }
                }
                println!(
                    "| {} | {n} | {name} | {:.1} / {:.1} | {:.1} / {:.1} | {}% | {wrong} |",
                    l.name,
                    percentile(&mut full, 0.5),
                    percentile(&mut full, 0.95),
                    percentile(&mut cut, 0.5),
                    percentile(&mut cut, 0.95),
                    found * 100 / runs
                );
            }
        }
    }
}

fn open(path: &Path) -> Connection {
    let c = Connection::open(path).unwrap();
    let _: String = c.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0)).unwrap();
    c.execute_batch("PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON")
        .unwrap();
    println!("<!-- SQLite {} -->", rusqlite::version());
    c
}

fn pages(c: &Connection) -> i64 {
    c.query_row("PRAGMA page_count", [], |r| r.get(0)).unwrap()
}
