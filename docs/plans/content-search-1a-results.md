# Content search, step 1a: measurement results

The measurement step 1a of `docs/plans/content-search.md` asks for. It decides the prefix
rule and checks the 1 GiB budget. Run on 2026-12-21 on the trixie dev VM (arm64, 4
vCPUs, 4 GB, Debian's SQLite 3.46.1, Rust 1.85.1), with
`TMPDIR=<disk> sh tools/content-bench.sh` (`src/vesper-search/examples/content-bench.rs`).

**Corpus:** 10,000 generated documents, 1,438 MiB of text, sizes log-uniform from 1 KiB to
1 MiB. Prose in ten languages from per-language vocabularies with Zipf word frequencies:
English 36%, Russian 10%, French 8%, German 8%, Spanish 6%, Greek 4%, Hindi 5%, Chinese
12%, Japanese 6%, Thai 5% (of the text). Rare words are planted in 3 documents each.
Indexed through the library (`put_text`, 50 documents per transaction), then
checkpointed. Times are warm-cache, 10 runs per query after one warm-up.

## Size

| | No prefix index | `prefix='3'` |
|---|---|---|
| `content.sqlite`, MiB per MiB of text | 1.65 | 1.79 |
| of which stored text (`texts_content`) | 1.20 | 1.20 |
| of which the index (`texts_data`, `texts_idx`) | 0.44 | 0.58 |
| Indexing (`put_text` alone) | 35 MiB/s | 33 MiB/s |

## Queries (ms, median / p95)

Ranked read without a limit, and through `search_content` with the plan's budgets
(ranked until 15 ms, then rowid order until 30 ms). Matching documents in brackets.

| Query | No prefix: ranked | `prefix='3'`: ranked | `prefix='3'`: with budget | Fell back |
|---|---|---|---|---|
| common word, 3 letters (691 to 4,625) | 2.8 / 4.1 | 3.0 / 4.2 | 3.0 / 4.3 | 0% |
| common word, 5+ letters, as typed (103 to 2,517) | 1.0 / 4.3 | 1.1 / 4.2 | 1.1 / 4.2 | 0% |
| rare word (3) | 0.2 / 0.2 | 0.2 / 0.2 | 0.2 / 0.2 | 0% |
| absent word (0) | 0.1 / 0.1 | 0.1 / 0.1 | 0.1 / 0.1 | 0% |
| 3-letter prefix, `"abc" *` (5,328 to 5,442) | **90 / 100** | **8.2 / 8.6** | | |
| 4-letter prefix (2,231; one query) | 3.8 / 3.9 | 3.8 / 3.8 | 3.8 / 3.9 | 0% |
| two words (976 to 2,435) | 8.6 / 10.3 | 8.7 / 10.5 | 8.7 / 10.6 | 0% |
| CJK phrase, 2 characters (29 to 835) | 9.1 / 29.8 | 9.4 / 30.3 | 9.4 / 15.9 | 20% |
| CJK phrase, 4 characters (1 to 6) | 39 / 72 | 38 / 70 | 31 / 32 | 100% |
| CJK phrase, 2 common characters (about 1,200) | 172 / 174 | 165 / 168 | 17 / 20 | 100% |

## Snippets, documents of 0.9 to 1 MiB (ms, median / p95)

| Match | FTS5 `snippet()` | FTS5 `highlight()` | `content::snippets` (scan) |
|---|---|---|---|
| frequent word | 1,159 / 3,565 | 191 / 606 | 1.4 / 1.9 |
| word of rank 2,000 (later in the text) | 24 / 34 | 14 / 20 | 2.5 / 15 |

Content search plus snippets for up to 8 results, within 30 ms (common, rare and CJK
queries): median 6.1 ms, p95 22 ms; every result got its snippet.

## What it implies

- **Prefix rule: `prefix='3'`, and the last word is a prefix from 3 characters.** Without
  the prefix index a 3-letter prefix costs 90 ms, six times the ranked budget; with it,
  8 ms. It costs 0.14 MiB per MiB of text (the file grows by 8%). Prefixes of 4 or more
  letters use the main index and stay under 5 ms. Built that way in this branch
  (`content::PREFIX_INDEX`, `PREFIX_MIN`).
- **Size and the budget.** The index alone is 0.44 of the text (0.58 with the prefix
  index), as in SQLite's email figure (743 MiB for 1,636 MiB, 0.45), so the plan's risk
  didn't happen. The file is larger than the text because FTS5 keeps the text itself
  (1.0 for Latin, Cyrillic, Greek and Devanagari) and the zero-width spaces put before each
  CJK and Thai letter (3 bytes each) double those scripts' text. Keep the 1 GiB default,
  but step 2b should count **the file's size**, not text bytes: 1 GiB then holds about
  570 MiB of extracted text in this mix (more for text without CJK), many thousands of
  documents at typical sizes.
- **Snippets can't use FTS5's `snippet()`.** It scores every match against every other:
  over a second on a large document full of a common word, and one call can't be
  interrupted. `highlight()` is linear but still hundreds of ms there. The branch reads
  the stored text in Rust and stops at the first match of any query word, folded as the
  tokenizer folds (SQLite's case folding, Latin diacritics): 1 to 15 ms. This is a
  deviation from the plan's "FTS5 `snippet()` per result"; the markers and cleaning are
  as planned.
- **Common words** stay well inside 15 ms at this size; the rowid fallback wasn't needed for
  any Latin, Cyrillic or Greek query.
- **CJK phrases are the weak spot.** Each Han character is a token, so a phrase reads the
  long position lists of common characters. Two common characters take 165 ms ranked;
  the rowid fallback then answers in 17 ms (results shown, not the best ranked). A rare
  4-character phrase takes 38 ms median and 70 ms p95, and the fallback can't help (it
  still reads every position list), so such a query gets few or no content results in
  the 30 ms. Options for before step 3's gate: index CJK as overlapping bigrams (as
  Lucene's CJK analyzer does: shorter lists), or accept it for v1. A real user's CJK
  share decides how much it matters; this corpus is 23% CJK.

## Not measured

- Real documents: the vocabularies are generated pseudo-words with Zipf frequencies,
  not real prose (real text has more repeated phrases, which may help compression).
- amd64 and the owner's laptop: the VM is arm64 on a Mac. Cold cache.
- A larger index (50,000+ documents) and the 1 GiB eviction (step 2b).
- `Match` end to end with the names search in parallel (step 3's gate).
