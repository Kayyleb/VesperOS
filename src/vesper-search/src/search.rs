//! search.rs
//!
//! Searching the index: candidates from the store, ranked in tiers.
//!
//! 0. The name starts with the query's name text.
//! 1. A word in the name starts with it.
//! 2. The name's initials start with it (`ir` for `invoice-report.pdf`; text of 2 to 8
//!    letters and digits).
//! 3. The name contains it.
//! 4. Only when 0 to 3 find nothing that may be shown: names within a typo or two.
//!
//! Before all of them comes a file or folder whose whole name is the text, or whose name
//! without its extension is, however many newer names start with it too. Of two unopened
//! ones, the whole name is first.
//!
//! A name found several ways keeps its best tier. Within a tier (and among exact names):
//! fewer typos, then files opened from search more often and more recently (step 2d-3, when
//! the user turned it on; `store::decayed`), then newer, then shorter names. Opened files
//! whose names match are read as candidates too, so one opened daily is found however old it
//! is. Opens never move a file to another tier, or before an exact name. Filters (`query`) are conditions on every
//! candidate lookup; a query of filters alone lists their matches newest first, opens
//! not counted.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use crate::fuzzy::{allowed_typos, substring_distance, trigrams};
pub use crate::query::MAX_QUERY;
use crate::query::{Filters, Query, parse};
use crate::store::{Candidate, Named, Result, Store, unix_now};

/// Candidates read per query before ranking. A common short query can match far more
/// names; the tiers above fill the results long before these run out.
const CANDIDATES: i64 = 2000;
/// At most this many pages of candidates per query (when many are filtered out).
const CANDIDATE_PAGES: i64 = 10;
/// At most this many exact names of each kind (`store::Named`) are looked up by themselves,
/// in one read: enough unless thousands of newer files of the same name may not be shown.
const EXACT: i64 = 5000;
/// Name text this long, of letters and digits only, is also looked up as initials.
const ACRONYM_LEN: std::ops::RangeInclusive<usize> = 2..=8;
/// Trigrams of a query used to find typo candidates.
const TYPO_TRIGRAMS: usize = 24;
/// A query of filters alone reads at most this many rows: past them, when `in:` or
/// `keep` rejected most, it shows what it found (best effort).
pub const FILTER_ROWS: usize = 20_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hit {
    pub id: i64,
    pub path: PathBuf,
    pub is_dir: bool,
    pub mtime: i64,
    pub size: i64,
    /// 0 to 4, as in the module documentation; 0 for a query of filters alone.
    pub tier: u8,
}

#[derive(Clone)]
struct Ranked {
    c: Candidate,
    tier: u8,
    typos: usize,
    named: Named,
}

/// The tier of a name `lname` found by a lookup whose own tier is `found`: better when
/// the name or a word in it starts with the text too.
fn text_tier(lname: &str, q: &str, found: u8) -> u8 {
    if lname.starts_with(q) {
        0
    } else if word_starts(lname, q) {
        1
    } else {
        found
    }
}

/// Adds a candidate found with `tier` for the text `q`, or lowers the tier of one found
/// before.
fn add(found: &mut HashMap<i64, Ranked>, c: Candidate, tier: u8, q: &str) {
    match found.get_mut(&c.id) {
        Some(r) => r.tier = r.tier.min(tier),
        None => {
            let named = c.named(q);
            found.insert(
                c.id,
                Ranked {
                    c,
                    tier,
                    typos: 0,
                    named,
                },
            );
        }
    }
}

/// The folders an `in:` filter accepts, by id; `None` without one.
type Within = Option<HashSet<i64>>;

/// True if a word in `name` (not only the whole name) starts with `query`: the match is
/// at the start or right after a character that isn't a letter or digit.
fn word_starts(name: &str, query: &str) -> bool {
    name.match_indices(query).any(|(i, _)| {
        i == 0
            || name[..i]
                .chars()
                .next_back()
                .is_some_and(|c| !c.is_alphanumeric())
    })
}

/// Up to `limit` results for `query` (name text and filters, see `query`), best first.
/// `keep` decides whether a path may be shown (exclusions, hidden files, whether it
/// still exists). Remembered opens count.
pub fn search(store: &Store, query: &str, limit: usize, keep: &dyn Fn(&Path) -> bool) -> Result<Vec<Hit>> {
    search_query(store, &parse(query), limit, keep, true)
}

/// `search`, for a query already parsed. Remembered opens count only when `opens` (the
/// policy's `remember_opens` as it is now): rows the writer hasn't deleted yet, after
/// the setting was turned off, are never used.
pub fn search_query(
    store: &Store,
    query: &Query,
    limit: usize,
    keep: &dyn Fn(&Path) -> bool,
    opens: bool,
) -> Result<Vec<Hit>> {
    // One snapshot: folders found for `in:` and the paths shown can't come from
    // different moments of a changing index.
    store.snapshot(|| search_now(store, query, limit, keep, opens))
}

fn search_now(
    store: &Store,
    query: &Query,
    limit: usize,
    keep: &dyn Fn(&Path) -> bool,
    opens: bool,
) -> Result<Vec<Hit>> {
    let f = &query.filters;
    // Without name text, `in:` alone shows nothing: listing everything under folders
    // found by name would need an index of descendants.
    let unlisted = f.ext.is_empty() && f.types.is_empty() && f.file == f.folder;
    if limit == 0 || f.impossible() || query.text.is_empty() && unlisted {
        return Ok(Vec::new());
    }
    let within: Within = if f.within.is_empty() {
        None
    } else {
        let mut set = HashSet::new();
        for text in &f.within {
            set.extend(store.folders_named(text)?);
        }
        if set.is_empty() {
            return Ok(Vec::new());
        }
        Some(set)
    };
    if query.text.is_empty() {
        return newest(store, f, &within, limit, keep);
    }
    let scores = if opens {
        store.open_scores(unix_now())?
    } else {
        Scores::new()
    };
    by_name(store, &query.text, f, &within, &scores, limit, keep)
}

/// A query of filters alone, with one that has an index: their matches, newest first.
fn newest(
    store: &Store,
    f: &Filters,
    within: &Within,
    limit: usize,
    keep: &dyn Fn(&Path) -> bool,
) -> Result<Vec<Hit>> {
    let mut cache = HashMap::new();
    let mut seen = HashSet::new();
    let mut hits = Vec::new();
    store.newest(f, FILTER_ROWS, &mut |c| {
        if !f.admits(c.is_dir, &c.ext, c.kinds) || !seen.insert(c.id) {
            return Ok(true);
        }
        if let Some(path) = store.path_of(c.id, &mut cache)? {
            if under(c.id, &cache, within) && keep(&path) {
                hits.push(Hit {
                    id: c.id,
                    path,
                    is_dir: c.is_dir,
                    mtime: c.mtime,
                    size: c.size,
                    tier: 0,
                });
            }
        }
        Ok(hits.len() < limit)
    })?;
    Ok(hits)
}

/// A query with name text, `q`, folded.
fn by_name(
    store: &Store,
    q: &str,
    f: &Filters,
    within: &Within,
    scores: &Scores,
    limit: usize,
    keep: &dyn Fn(&Path) -> bool,
) -> Result<Vec<Hit>> {
    let len = q.chars().count();
    let acronym = ACRONYM_LEN.contains(&len) && q.chars().all(char::is_alphanumeric);

    // Candidates come in pages, newest first. Usually one page fills the results; more
    // are read only when `keep` or `in:` rejects many (files moved or excluded since
    // the last crawl), so a stale index can't hide a file that still exists. Bounded.
    // Pages are in the order `resolve` ranks a tier (newest, shorter, lower id), so a
    // tie at a page's edge can't hide the name that ranks first.
    let mut found: HashMap<i64, Ranked> = HashMap::new();
    let mut seen = Seen::default();
    let mut hits = Vec::new();
    // Whether each lookup still reads pages. Trigram matching needs 3 characters, so
    // shorter text finds name starts and initials only.
    let mut want_starts = true;
    let mut read_all_starts = false;
    let mut want_acronyms = acronym;
    let mut want_contains = len >= 3;
    // Opened files that match, in the tier the lookups below would give them.
    if !scores.is_empty() {
        for (c, by_initials) in store.opened_where(q, f, len >= 3, acronym)? {
            if scores.contains_key(&c.id) {
                let tier = text_tier(&c.lname, q, if by_initials { 2 } else { 3 });
                add(&mut found, c, tier, q);
            }
        }
    }
    for page in 0..CANDIDATE_PAGES {
        let offset = page * CANDIDATES;
        let mut more_starts = false;
        let mut more_acronyms = false;
        let mut more_contains = false;
        if want_starts {
            let starts = store.prefix_where(q, f, CANDIDATES, offset)?;
            more_starts = starts.len() as i64 == CANDIDATES;
            read_all_starts = !more_starts;
            for c in starts {
                add(&mut found, c, 0, q);
            }
        }
        if want_acronyms {
            let initials = store.acronym_where(q, f, CANDIDATES, offset)?;
            more_acronyms = initials.len() as i64 == CANDIDATES;
            for c in initials {
                let tier = text_tier(&c.lname, q, 2);
                add(&mut found, c, tier, q);
            }
        }
        if want_contains {
            let contains = store.substring_where(q, f, CANDIDATES, offset)?;
            more_contains = contains.len() as i64 == CANDIDATES;
            for c in contains {
                let tier = text_tier(&c.lname, q, 3);
                add(&mut found, c, tier, q);
            }
        }
        hits = resolve(
            store,
            found.values().cloned().collect(),
            within,
            scores,
            limit,
            keep,
            &mut seen,
        )?;
        // A later page holds older matches. Name starts are read on while fewer than
        // `limit` are shown, initials while fewer than `limit` of tiers 0 to 2 are, and
        // substrings while the results aren't full. Best effort: an older name found by
        // its initials or a substring that a word start lifts to tier 1 isn't looked
        // for once the results are full of tier 2 (or 3). A lookup that stops reads no
        // more pages, even while another goes on.
        let shown = |tier: u8| hits.iter().filter(|h| h.tier <= tier).count();
        want_starts = more_starts && shown(0) < limit;
        want_acronyms = more_acronyms && shown(2) < limit;
        want_contains = more_contains && hits.len() < limit;
        if !want_starts && !want_acronyms && !want_contains {
            break;
        }
    }

    // Newer names that only start with the text may have kept an exact name out of the pages
    // read. It is looked for by itself, unless as many exact ones are shown already: those
    // are newer than any not read.
    if !read_all_starts {
        for named in [Named::Whole, Named::Stem] {
            let shown = hits
                .iter()
                .filter(|h| found.get(&h.id).is_some_and(|r| r.named <= named));
            if shown.count() >= limit {
                break;
            }
            let exact = store.named_where(q, named, f, EXACT, 0)?;
            let new = exact.iter().any(|c| !found.contains_key(&c.id));
            for c in exact {
                add(&mut found, c, 0, q);
            }
            if new {
                let ranked = found.values().cloned().collect();
                hits = resolve(store, ranked, within, scores, limit, keep, &mut seen)?;
            }
        }
    }

    // The typo fallback runs when nothing can be shown, not merely when nothing matched:
    // exact matches that are all excluded or deleted must not hide a visible typo match.
    // It is best effort: a typo can leave a name sharing no trigram with the query
    // ("abcde" and "abxde"), and then it isn't found.
    let max = allowed_typos(len);
    if !hits.is_empty() || max == 0 {
        return Ok(hits);
    }
    let pattern: Vec<char> = q.chars().collect();
    let mut fuzzy = Vec::new();
    for c in store.any_trigram_where(&trigrams(q, TYPO_TRIGRAMS), f, CANDIDATES)? {
        let typos = substring_distance(&pattern, &c.lname.chars().collect::<Vec<_>>());
        if typos <= max {
            fuzzy.push(Ranked {
                c,
                tier: 4,
                typos,
                named: Named::Part,
            });
        }
    }
    resolve(store, fuzzy, within, scores, limit, keep, &mut seen)
}

/// Decayed open scores by entry id (`Store::open_scores`); empty when opens are off.
type Scores = HashMap<i64, f64>;

/// What one search has learned about entries: their paths' parts, and for each entry
/// tried, its path if `in:` and `keep` allow it. Later pages reuse both.
#[derive(Default)]
struct Seen {
    parts: HashMap<i64, (i64, Vec<u8>)>,
    shown: HashMap<i64, Option<PathBuf>>,
}

/// Whether entry `id`, whose path `cache` now holds, has a folder from `within` above
/// it (its root included, itself not).
fn under(id: i64, cache: &HashMap<i64, (i64, Vec<u8>)>, within: &Within) -> bool {
    let Some(set) = within else {
        return true;
    };
    let mut current = cache.get(&id).map_or(0, |(parent, _)| *parent);
    // Bounded as `path_of` is.
    for _ in 0..4096 {
        if current == 0 {
            return false;
        }
        if set.contains(&current) {
            return true;
        }
        current = cache.get(&current).map_or(0, |(parent, _)| *parent);
    }
    false
}

/// Sorts candidates (exact names before the others; then tier, typos, open score, the whole
/// name before the name without its extension, newest, shortest name) and returns the
/// first `limit` that `in:` and `keep` allow, with their paths.
fn resolve(
    store: &Store,
    mut ranked: Vec<Ranked>,
    within: &Within,
    scores: &Scores,
    limit: usize,
    keep: &dyn Fn(&Path) -> bool,
    seen: &mut Seen,
) -> Result<Vec<Hit>> {
    ranked.sort_by_key(|r| {
        (
            r.named == Named::Part,
            r.tier,
            r.typos,
            // Scores are finite and not negative, so their bits sort as they do.
            Reverse(scores.get(&r.c.id).copied().unwrap_or(0.0).to_bits()),
            r.named,
            Reverse(r.c.mtime),
            r.c.lname.chars().count(),
            r.c.id,
        )
    });
    let mut hits = Vec::new();
    for r in ranked {
        if hits.len() == limit {
            break;
        }
        let path = match seen.shown.get(&r.c.id) {
            Some(known) => known.clone(),
            None => {
                let path = store
                    .path_of(r.c.id, &mut seen.parts)?
                    .filter(|p| under(r.c.id, &seen.parts, within) && keep(p));
                seen.shown.insert(r.c.id, path.clone());
                path
            }
        };
        if let Some(path) = path {
            hits.push(Hit {
                id: r.c.id,
                path,
                is_dir: r.c.is_dir,
                mtime: r.c.mtime,
                size: r.c.size,
                tier: r.tier,
            });
        }
    }
    Ok(hits)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store_with(names: &[(&str, i64)]) -> Store {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        for (name, mtime) in names {
            s.upsert(root, name.as_bytes(), false, 1, *mtime, g).unwrap();
        }
        s
    }

    fn names(hits: &[Hit]) -> Vec<String> {
        hits.iter()
            .map(|h| h.path.file_name().unwrap().to_string_lossy().into_owned())
            .collect()
    }

    fn all(_: &Path) -> bool {
        true
    }

    #[test]
    fn tiers_order_prefix_then_word_start_then_substring() {
        let s = store_with(&[
            ("my-report.txt", 300),
            ("unreported.txt", 400),
            ("Report.pdf", 100),
        ]);
        let hits = search(&s, "report", 10, &all).unwrap();
        assert_eq!(names(&hits), ["Report.pdf", "my-report.txt", "unreported.txt"]);
        assert_eq!(hits.iter().map(|h| h.tier).collect::<Vec<_>>(), [0, 1, 3]);
    }

    #[test]
    fn newer_first_within_a_tier_then_shorter() {
        let s = store_with(&[("notes-old.txt", 100), ("notes-new.txt", 200), ("notes.txt", 100)]);
        assert_eq!(
            names(&search(&s, "note", 10, &all).unwrap()),
            ["notes-new.txt", "notes.txt", "notes-old.txt"]
        );
    }

    #[test]
    fn a_typo_finds_the_file_only_when_nothing_matches_exactly() {
        let s = store_with(&[
            ("Invoice-2026.pdf", 1),
            ("voice-memo.m4a", 1),
            ("voicr.txt", 1),
            ("inventory.ods", 1),
        ]);
        let hits = search(&s, "invoce", 10, &all).unwrap();
        assert_eq!(names(&hits), ["Invoice-2026.pdf"]);
        assert_eq!(hits[0].tier, 4);
        // "voice" matches exactly, so "voicr.txt" (one typo away) is not mixed in.
        assert_eq!(
            names(&search(&s, "voice", 10, &all).unwrap()),
            ["voice-memo.m4a", "Invoice-2026.pdf"]
        );
    }

    #[test]
    fn typo_tolerance_has_limits() {
        let s = store_with(&[
            ("invoice.pdf", 1),
            ("mother.jpg", 1),
            ("syntax.md", 1),
            ("weather.csv", 1),
        ]);
        assert!(
            search(&s, "ivnoxce", 10, &all).unwrap().is_empty(),
            "3 edits in 7 characters"
        );
        // These share "inv" with invoice, so they reach the distance check and fail it.
        assert!(
            search(&s, "invoxxe", 10, &all).unwrap().is_empty(),
            "2 edits in 7 characters"
        );
        assert!(
            search(&s, "invxxxxe", 10, &all).unwrap().is_empty(),
            "4 edits in 8 characters"
        );
        assert_eq!(
            names(&search(&s, "invoyce", 10, &all).unwrap()),
            ["invoice.pdf"],
            "7 characters, 1 typo"
        );
        assert_eq!(
            names(&search(&s, "invoiceez", 10, &all).unwrap()),
            ["invoice.pdf"],
            "9 may have 2"
        );
        // Up to 4 characters, no typos: these share 3 letters with names above.
        for q in ["inx", "invx", "the1", "zthe", "taxi"] {
            assert!(search(&s, q, 10, &all).unwrap().is_empty(), "{q}");
        }
    }

    #[test]
    fn fewer_typos_rank_first_in_the_fallback() {
        // Both within 2 edits of "invoicex"; the closer one wins although it is older.
        let s = store_with(&[("invoize.pdf", 200), ("invoice.pdf", 100)]);
        assert_eq!(
            names(&search(&s, "invoicex", 10, &all).unwrap()),
            ["invoice.pdf", "invoize.pdf"]
        );
    }

    #[test]
    fn very_long_queries_are_cut_and_stay_fast() {
        let s = store_with(&[("a.txt", 1)]);
        let long = "x".repeat(10_000);
        let started = std::time::Instant::now();
        assert!(search(&s, &long, 10, &all).unwrap().is_empty());
        // Generous bound: the cut keeps the fallback's work small even in debug builds.
        assert!(started.elapsed().as_secs() < 2);
        // Cut to exactly 255 characters: the first 255 match a name exactly (tier 0, no
        // typo), and the 100 q's after them, which match nothing, are dropped.
        let name = format!("{}.txt", "y".repeat(255));
        let s = store_with(&[(name.as_str(), 1)]);
        let query = format!("{}{}", "y".repeat(255), "q".repeat(100));
        let hits = search(&s, &query, 10, &all).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].tier, 0);
        // One character more than the cut would be a typo at best (tier 4).
        let name = format!("{}.txt", "y".repeat(254));
        let s = store_with(&[(name.as_str(), 1)]);
        assert_eq!(search(&s, &query, 10, &all).unwrap()[0].tier, 4);
    }

    #[test]
    fn many_matches_keep_the_newest() {
        let names_owned: Vec<(String, i64)> = (0..3000).map(|i| (format!("photo-{i:05}.jpg"), i)).collect();
        let refs: Vec<(&str, i64)> = names_owned.iter().map(|(n, m)| (n.as_str(), *m)).collect();
        let s = store_with(&refs);
        let hits = search(&s, "hoto", 3, &all).unwrap();
        assert_eq!(
            names(&hits),
            ["photo-02999.jpg", "photo-02998.jpg", "photo-02997.jpg"]
        );
    }

    /// `exact` (old) with 2,500 newer names that start with the same text: more than a page.
    fn crowded(exact: &[&str], newer: &str) -> Store {
        let mut names: Vec<(String, i64)> = exact.iter().map(|n| (n.to_string(), 1)).collect();
        names.extend((0..2500).map(|i| (format!("{newer}{i}.txt"), 100 + i)));
        tree(&names.iter().map(|(n, m)| (n.as_str(), *m)).collect::<Vec<_>>())
    }

    #[test]
    fn an_exact_name_is_first_however_many_newer_names_match() {
        let s = crowded(&["budget.ods", "Budget/"], "budget-");
        // The whole name (the folder), then the name without its extension.
        let hits = find(&s, "budget");
        assert_eq!(hits.len(), 20);
        assert_eq!(hits[..3], ["Budget", "budget.ods", "budget-2499.txt"]);
        assert_eq!(find(&s, "BUDGET.ods"), ["budget.ods"]);
        // Only the exact name's place changed: the rest are newest first.
        assert_eq!(hits[19], "budget-2482.txt");
        assert_eq!(find(&s, "budge")[0], "budget-2499.txt");
    }

    #[test]
    fn an_exact_name_is_found_behind_newer_ones_that_may_not_be_shown() {
        let mut names: Vec<(String, i64)> = (0..2500).map(|i| (format!("budget.{i}"), i)).collect();
        names.extend((0..2500).map(|i| (format!("budget-{i}"), 10_000 + i)));
        let s = store_with(&names.iter().map(|(n, m)| (n.as_str(), *m)).collect::<Vec<_>>());
        let keep = |p: &Path| p.ends_with("budget.0") || p.to_string_lossy().contains("budget-");
        let hits = search(&s, "budget", 2, &keep).unwrap();
        assert_eq!(super::tests::names(&hits), ["budget.0", "budget-2499"]);
    }

    #[test]
    fn short_text_finds_exact_names_first_too() {
        assert_eq!(find(&crowded(&["a.txt"], "a"), "a")[0], "a.txt");
        assert_eq!(find(&crowded(&["ab/"], "ab"), "ab")[0], "ab");
    }

    #[test]
    fn exact_names_are_folded_as_the_search_folds() {
        // Final and other sigma, capital or not.
        let s = crowded(&["Λόγος.txt"], "λόγος-");
        for q in ["λόγος", "ΛΌΓΟΣ", "λόγοσ"] {
            assert_eq!(find(&s, q)[0], "Λόγος.txt", "{q}");
        }
        let s = crowded(&["İzmir/"], "izmir ");
        for q in ["izmir", "İZMİR", "Izmir"] {
            assert_eq!(find(&s, q)[0], "İzmir", "{q}");
        }
    }

    #[test]
    fn the_whole_name_is_before_a_name_with_one_more_extension() {
        let s = tree(&[("notes.txt", 1), ("notes.txt.bak", 9), ("notes.txt-old", 10)]);
        assert_eq!(
            find(&s, "notes.txt"),
            ["notes.txt", "notes.txt.bak", "notes.txt-old"]
        );
        // A folder has no extension, and a name's first dot isn't its extension's.
        let s = tree(&[("v1.2/", 1), ("v1.old.txt", 2), ("v1-new.txt", 3)]);
        assert_eq!(find(&s, "v1"), ["v1-new.txt", "v1.old.txt", "v1.2"]);
    }

    #[test]
    fn exact_names_keep_the_filters_and_what_may_be_shown() {
        let mut names: Vec<(String, i64)> = vec![
            ("work/".into(), 1),
            ("work/plan.pdf".into(), 2),
            ("plan.pdf".into(), 3),
            ("plan/".into(), 4),
        ];
        names.extend((0..2500).map(|i| (format!("work/plan {i}.pdf"), 100 + i)));
        let s = tree(&names.iter().map(|(n, m)| (n.as_str(), *m)).collect::<Vec<_>>());
        assert_eq!(
            find(&s, "plan in:work")[..2],
            ["work/plan.pdf", "work/plan 2499.pdf"]
        );
        assert_eq!(find(&s, "plan ext:pdf")[..2], ["plan.pdf", "work/plan.pdf"]);
        assert_eq!(find(&s, "plan folder:"), ["plan"]);
        let keep = |p: &Path| p.starts_with("/home/me/work");
        assert_eq!(
            rel(&search(&s, "plan", 2, &keep).unwrap()),
            ["work/plan.pdf", "work/plan 2499.pdf"]
        );
    }

    #[test]
    fn opens_order_exact_names_and_then_the_others() {
        let s = crowded(
            &["report.pdf", "report.odt", "report/", "report-2023.ods"],
            "report ",
        );
        let now = unix_now();
        for name in ["report.pdf", "report-2023.ods"] {
            let id = s.find(&Path::new("/home/me").join(name)).unwrap().unwrap();
            assert!(s.record_open(id, now).unwrap());
        }
        assert_eq!(
            find(&s, "report")[..5],
            [
                "report.pdf",
                "report",
                "report.odt",
                "report-2023.ods",
                "report 2499.txt"
            ]
        );
        let off = search_query(&s, &parse("report"), 20, &all, false).unwrap();
        assert_eq!(
            rel(&off)[..4],
            ["report", "report.pdf", "report.odt", "report 2499.txt"]
        );
    }

    #[test]
    fn the_lookups_and_named_agree_on_exact_names() {
        let s = tree(&[
            ("a", 1),
            ("A/", 2),
            ("a.b", 3),
            ("a.b.c", 9),
            ("a.b/", 9),
            ("a.", 9),
            ("a..b", 9),
            ("ab", 9),
            ("a.ß", 4),
        ]);
        for q in ["a", "a.", "a.b", "a..b"] {
            for named in [Named::Whole, Named::Stem] {
                let by_lookup = s.named_where(q, named, &Filters::default(), 100, 0).unwrap();
                let mut all = s.prefix(q, 100, 0).unwrap();
                all.retain(|c| c.named(q) == named);
                let ids = |v: &[Candidate]| v.iter().map(|c| c.id).collect::<Vec<_>>();
                assert_eq!(ids(&by_lookup), ids(&all), "{q} {named:?}");
                assert!(named == Named::Stem || !all.is_empty(), "{q}");
            }
        }
    }

    #[test]
    fn short_queries_match_name_starts_only() {
        let s = store_with(&[("ab-notes.txt", 1), ("cab.txt", 1)]);
        assert_eq!(names(&search(&s, "ab", 10, &all).unwrap()), ["ab-notes.txt"]);
        assert_eq!(names(&search(&s, "a", 10, &all).unwrap()), ["ab-notes.txt"]);
    }

    #[test]
    fn empty_query_and_zero_limit_return_nothing() {
        let s = store_with(&[("a.txt", 1)]);
        assert!(search(&s, "   ", 10, &all).unwrap().is_empty());
        assert!(search(&s, "a.txt", 0, &all).unwrap().is_empty());
    }

    #[test]
    fn query_is_trimmed_and_case_folded() {
        let s = store_with(&[("Budget.ODS", 1)]);
        assert_eq!(
            names(&search(&s, "  BUDGET.o ", 10, &all).unwrap()),
            ["Budget.ODS"]
        );
    }

    #[test]
    fn keep_filters_results_and_the_limit_counts_kept_ones() {
        let s = store_with(&[("plan-a.txt", 3), ("plan-b.txt", 2), ("plan-c.txt", 1)]);
        let keep = |p: &Path| !p.ends_with("plan-a.txt");
        assert_eq!(
            names(&search(&s, "plan", 2, &keep).unwrap()),
            ["plan-b.txt", "plan-c.txt"]
        );
    }

    #[test]
    fn word_starts_follows_non_alphanumeric_boundaries() {
        assert!(word_starts("my-report", "report"));
        assert!(word_starts("my report", "report"));
        assert!(word_starts("report", "report"));
        assert!(!word_starts("unreported", "report"));
        assert!(word_starts("unreported report", "report"));
        assert!(word_starts("año-über", "über"));
    }

    /// A store with a small type table, and folders: names ending in `/` are folders,
    /// and a name `a/b` goes in folder `a` (made first).
    fn tree(entries: &[(&str, i64)]) -> Store {
        let table = crate::mime::MimeTable::parse(
            b"50:application/pdf:*.pdf\n50:image/png:*.png\n\
              50:application/vnd.oasis.opendocument.presentation:*.odp\n",
            b"",
        );
        let s = Store::open_in_memory_with(std::sync::Arc::new(table)).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/home/me"), g).unwrap();
        let mut dirs: HashMap<String, i64> = HashMap::new();
        for (name, mtime) in entries {
            let is_dir = name.ends_with('/');
            let name = name.trim_end_matches('/');
            let (parent, leaf) = match name.rsplit_once('/') {
                Some((dir, leaf)) => (dirs[dir], leaf),
                None => (root, name),
            };
            let id = s.upsert(parent, leaf.as_bytes(), is_dir, 1, *mtime, g).unwrap();
            if is_dir {
                dirs.insert(name.to_string(), id);
            }
        }
        s
    }

    fn rel(hits: &[Hit]) -> Vec<String> {
        hits.iter()
            .map(|h| {
                h.path
                    .strip_prefix("/home/me")
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            })
            .collect()
    }

    fn find(s: &Store, q: &str) -> Vec<String> {
        rel(&search(s, q, 20, &all).unwrap())
    }

    #[test]
    fn filters_narrow_name_text_matches() {
        let s = tree(&[
            ("report.pdf", 1),
            ("report.png", 2),
            ("reports/", 3),
            ("annual-report.odp", 4),
        ]);
        assert_eq!(find(&s, "report ext:pdf"), ["report.pdf"]);
        assert_eq!(find(&s, "ext:PDF;png report"), ["report.png", "report.pdf"]);
        assert_eq!(find(&s, "report folder:"), ["reports"]);
        assert_eq!(
            find(&s, "report file:"),
            ["report.png", "report.pdf", "annual-report.odp"]
        );
        assert_eq!(
            find(&s, "report type:document"),
            ["report.pdf", "annual-report.odp"]
        );
        assert_eq!(find(&s, "report type:presentation"), ["annual-report.odp"]);
        assert!(find(&s, "report file: folder:").is_empty());
        assert!(find(&s, "report ext:txt").is_empty());
    }

    #[test]
    fn invalid_filters_are_searched_as_name_text() {
        let s = tree(&[("type:foo notes.png", 1), ("notes.png", 2)]);
        assert_eq!(find(&s, "type:foo"), ["type:foo notes.png"]);
    }

    #[test]
    fn filters_alone_list_matches_newest_first() {
        let s = tree(&[
            ("a.pdf", 5),
            ("b.png", 4),
            ("c.pdf", 3),
            ("d.odp", 6),
            ("docs/", 7),
            ("docs/e.pdf", 1),
        ]);
        assert_eq!(find(&s, "ext:pdf"), ["a.pdf", "c.pdf", "docs/e.pdf"]);
        assert_eq!(find(&s, "ext:png;pdf"), ["a.pdf", "b.png", "c.pdf", "docs/e.pdf"]);
        assert_eq!(
            find(&s, "type:document"),
            ["d.odp", "a.pdf", "c.pdf", "docs/e.pdf"]
        );
        // A presentation is also a document: listed once.
        assert_eq!(find(&s, "type:document;presentation").len(), 4);
        assert_eq!(find(&s, "folder:"), ["docs"]);
        assert_eq!(find(&s, "file:").len(), 5);
        assert_eq!(find(&s, "file: ext:png"), ["b.png"]);
        assert!(find(&s, "folder: ext:pdf").is_empty());
        let hits = search(&s, "ext:pdf", 2, &all).unwrap();
        assert_eq!(rel(&hits), ["a.pdf", "c.pdf"]);
        assert!(hits.iter().all(|h| h.tier == 0));
        let keep = |p: &Path| !p.ends_with("a.pdf");
        assert_eq!(
            rel(&search(&s, "ext:pdf", 20, &keep).unwrap()),
            ["c.pdf", "docs/e.pdf"]
        );
    }

    #[test]
    fn in_keeps_items_below_a_folder_whose_name_contains_the_text() {
        let s = tree(&[
            ("Tax Returns/", 1),
            ("Tax Returns/2024/", 2),
            ("Tax Returns/2024/return.pdf", 3),
            ("Tax Returns/notes.png", 4),
            ("old tax/", 5),
            ("old tax/Tax Returns/", 6),
            ("old tax/Tax Returns/return-old.pdf", 7),
            ("return.pdf", 8),
        ]);
        assert_eq!(
            find(&s, "return in:\"tax returns\""),
            [
                "Tax Returns/2024/return.pdf",
                "old tax/Tax Returns/return-old.pdf"
            ]
        );
        // The item's own name doesn't count; nested matches give one result each.
        assert_eq!(
            find(&s, "in:tax ext:pdf"),
            [
                "old tax/Tax Returns/return-old.pdf",
                "Tax Returns/2024/return.pdf"
            ]
        );
        // Short text: by scanning folder names.
        assert_eq!(find(&s, "in:20 return"), ["Tax Returns/2024/return.pdf"]);
        // The root counts as a folder above everything.
        assert_eq!(find(&s, "in:me folder:").len(), 4);
        // Unfinished quote (still typing).
        assert_eq!(find(&s, "ext:png in:\"tax ret"), ["Tax Returns/notes.png"]);
        // Several in: values: any of them.
        assert_eq!(find(&s, "in:2024 in:old ext:pdf").len(), 2);
    }

    #[test]
    fn in_alone_or_with_no_such_folder_shows_nothing() {
        let s = tree(&[("Work/", 1), ("Work/a.pdf", 2)]);
        assert!(find(&s, "in:work").is_empty());
        assert!(find(&s, "in:nowhere ext:pdf").is_empty());
        assert!(find(&s, "a in:nowhere").is_empty());
        assert_eq!(find(&s, "in:work ext:pdf"), ["Work/a.pdf"]);
    }

    #[test]
    fn the_typo_fallback_keeps_the_filters() {
        let s = tree(&[("invoice.pdf", 1), ("invoice.png", 2)]);
        let hits = search(&s, "invoce ext:pdf", 20, &all).unwrap();
        assert_eq!(rel(&hits), ["invoice.pdf"]);
        assert_eq!(hits[0].tier, 4);
    }

    #[test]
    fn filters_alone_read_at_most_filter_rows() {
        // The one match under "keep" is older than FILTER_ROWS other matches.
        let mut names: Vec<(String, i64)> = vec![
            ("keep/".into(), 0),
            ("keep/old.pdf".into(), 0),
            ("other/".into(), 0),
        ];
        let newer = FILTER_ROWS;
        names.extend((0..newer).map(|i| (format!("other/{i}.pdf"), 10 + i as i64)));
        let refs: Vec<(&str, i64)> = names.iter().map(|(n, m)| (n.as_str(), *m)).collect();
        let s = tree(&refs);
        assert!(find(&s, "in:keep ext:pdf").is_empty(), "past the bound");
        // With name text, the pages of candidates find it.
        assert_eq!(find(&s, "old in:keep ext:pdf"), ["keep/old.pdf"]);
        let s = tree(&refs[..refs.len() - 2]);
        assert_eq!(find(&s, "in:keep ext:pdf"), ["keep/old.pdf"], "within the bound");
    }
}
