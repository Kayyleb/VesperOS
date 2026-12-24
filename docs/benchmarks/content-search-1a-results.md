# Content search, step 1a: measurement results

**Since then:** Chinese, Japanese, Thai and Korean are indexed in pairs of letters and the
text is stored apart from the index, so the figures for size and for those languages below
are out of date; `docs/benchmarks/content-search-cjk-results.md` has the new ones.

The measurement step 1a of `docs/plans/content-search.md` asks for. It decides the prefix
rule and checks the 1 GiB budget. Run on 2026-12-21 on the trixie dev VM (arm64, 4
vCPUs, 4 GB, Debian's SQLite 3.46.1, Rust 1.85.1), with
`TMPDIR=<disk> sh tools/bench/content-bench.sh` (`src/vesper-search/examples/content-bench.rs`).

**Corpus:** 10,000 generated documents, 1,438 MiB of text, sizes log-uniform from 1 KiB to
1 MiB. Prose in ten languages from per-language vocabularies with Zipf word frequencies:
English 36%, Russian 10%, French 8%, German 8%, Spanish 6%, Greek 4%, Hindi 5%, Chinese
12%, Japanese 6%, Thai 5% (of the text). Rare words are planted in 3 documents each.
Indexed through the library (`put_text`, 50 documents per transaction), then
checkpointed. Times are warm-cache, 10 runs per query after one warm-up. The queries are
English, French, Russian and Chinese; none was in Greek, Hindi, Japanese or Thai, or in
German or Spanish.

The tables come from the first version of the index. The review of PR #43 then changed its
format (see "Changed after the measurement"). On 300 documents on a Mac, file size and
query times were the same before and after.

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

The 3-letter row was measured when a 3-letter word was still searched as a whole word,
before the last word became a prefix from 3 characters. Typed today it is a prefix, and
costs what the "3-letter prefix" row says.

| Query | No prefix: ranked | `prefix='3'`: ranked | `prefix='3'`: with budget | Fell back |
|---|---|---|---|---|
| common word, 3 letters, as a whole word (691 to 4,625) | 2.8 / 4.1 | 3.0 / 4.2 | 3.0 / 4.3 | 0% |
| common word, 5+ letters, as typed (103 to 2,517) | 1.0 / 4.3 | 1.1 / 4.2 | 1.1 / 4.2 | 0% |
| rare word (3) | 0.2 / 0.2 | 0.2 / 0.2 | 0.2 / 0.2 | 0% |
| absent word (0) | 0.1 / 0.1 | 0.1 / 0.1 | 0.1 / 0.1 | 0% |
| 3-letter prefix, `"abc" *` (5,328 to 5,442) | **90 / 100** | **8.2 / 8.6** | | |
| 4-letter prefix (2,231; one query) | 3.8 / 3.9 | 3.8 / 3.8 | 3.8 / 3.9 | 0% |
| two words (976 to 2,435) | 8.6 / 10.3 | 8.7 / 10.5 | 8.7 / 10.6 | 0% |
| Chinese phrase, 2 characters (29 to 835) | 9.1 / 29.8 | 9.4 / 30.3 | 9.4 / 15.9 | 20% |
| Chinese phrase, 4 characters (1 to 6) | 39 / 72 | 38 / 70 | 31 / 32 | 100% |
| Chinese phrase, 2 common characters (about 1,200) | 172 / 174 | 165 / 168 | 17 / 20 | 100% |

## Snippets, documents of 0.9 to 1 MiB (ms, median / p95)

| Match | FTS5 `snippet()` | FTS5 `highlight()` | `content::snippets` (scan) |
|---|---|---|---|
| frequent word | 1,159 / 3,565 | 191 / 606 | 1.4 / 1.9 |
| word of rank 2,000 (later in the text) | 24 / 34 | 14 / 20 | 2.5 / 15 |

The query repeats the word (`word word`). `snippet()`'s cost grows with the square of the
matches it counts, so one word costs roughly a quarter of the 1.2 s: still ten times the
whole budget.

Content search plus snippets for up to 8 results, within 30 ms: median 6.1 ms, p95 22 ms;
every result got its snippet. **This covers only** common 3-letter words (whole words, as
above), rare words and 2-character Chinese phrases. It says nothing about longer phrases
in scripts written without spaces, which don't fit the budget (below).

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
  about 0.3 s on a large document full of a common word, over a second when the query has
  the word twice, and one call can't be interrupted. `highlight()` is linear but still
  hundreds of ms there. The branch reads the stored text in Rust and stops at the first
  match of any query word, folded as the tokenizer folds (SQLite's case folding, Latin
  diacritics): 1 to 15 ms. It looks at the clock every 1,000 words, and gives up on the
  snippet when the budget is spent. This is a deviation from the plan's
  "FTS5 `snippet()` per result"; the markers and cleaning are as planned.
- **Common words** stay well inside 15 ms at this size; the rowid fallback wasn't needed for
  any English, French or Russian query.
- **In Chinese, Japanese and Thai, a document that is there may not be found.** Each letter
  of a script written without spaces is a token, so a phrase reads the long position lists
  of common letters, and one that isn't read by the deadline gives **no results**, not
  slower or worse ones. Two common Chinese characters take 165 ms ranked; there the rowid
  fallback answers in 17 ms (results shown, not the best ranked). It can't help a rarer
  phrase, for which it must read every position list too: the 4-character Chinese phrases
  took 38 ms median and 70 ms p95, all past the ranked budget. Thai has the same problem
  and wasn't measured here. An independent check on another machine found no results at all
  within the budget in about a third to two thirds of runs, for ordinary Thai phrases of 6
  to 8 letters and Japanese ones of 8 characters. Lao, Khmer and Myanmar are stored the
  same way, so expect the same. To settle before step 3's gate: index these scripts as
  overlapping bigrams (as Lucene's CJK analyzer does: shorter lists), or accept it for v1
  and say so to the user. How much it matters depends on the user's languages; this corpus
  is 23% Chinese, Japanese and Thai.

## Changed after the measurement

The review of PR #43 changed the format and what follows from it. Measured on a Mac, not
the VM (Apple M2 Pro, macOS 27.2, its SQLite; one run): 300 generated documents, 46 MiB of
text, `prefix='3'`.

| Re-key after a names rebuild | Before | After |
|---|---|---|
| every document still there | 48.0 s, WAL 140 MiB | 1.7 ms, WAL under 0.1 MiB |
| one in ten gone | 54.0 s, WAL 139 MiB | 1.3 s, WAL 8 MiB |

- **Each text has its own id**, and `docs` maps it to the names index's `entries.id`. A
  re-key changes only `docs` rows; the plan's "text is reinserted" no longer holds. What
  is left is deleting the texts of files that are gone, about 45 ms each here, in small
  transactions after the re-key. If nearly every file is gone or has a new inode (a
  restored backup), deleting the index and starting again is faster than the re-key.
- **A re-key matches inode, size and time**, not the device number, which can change at a
  boot; that only decides between several matches. The plan's other comparisons with
  `dev` (at start, on events, at query time) need the same care in step 2a, or a boot
  could throw every text away.
- **Storing a text is all or nothing** (a savepoint). That costs 0.1 ms per 2 KB document and
  0.4 ms per 20 KB one; `put_text` on this corpus went from 35 to 33 MiB/s. Replacing 100
  documents of 20 KB in one batch went from 13 to 23 ms each.
- **The file can shrink**: `auto_vacuum=INCREMENTAL` and `Store::release_free_pages` (1 MiB
  per step took at most 11 ms). Only the text's pages come free that way. FTS5's
  index keeps half-empty pages until its segments are merged: with half of 1,000
  documents deleted, a 36 MiB file went to 25 MiB, and to 18 MiB after FTS5's `merge`
  command. Step 2b needs both for a lower budget.

## Not measured

- Real documents: the vocabularies are generated pseudo-words with Zipf frequencies,
  not real prose (real text has more repeated phrases, which may help compression).
- amd64 and the owner's laptop: the VM is arm64 on a Mac. Cold cache.
- A larger index (50,000+ documents) and the 1 GiB eviction (step 2b).
- Thai, Japanese, Greek, German, Spanish and Hindi queries (Thai and Japanese: see the
  independent check above).
- Deletes and replacements, on the VM. The independent check saw 55 to 70 ms for a 100 KB
  document; a batch of changed files takes that long each.
- `Match` end to end with the names search in parallel (step 3's gate).

## To decide before PDF support

Text is stored as it comes apart from NFC, so a ligature stays one letter (`ﬁ` in `ﬁle`
isn't found by `file`) and a soft hyphen splits its word in two. Both are common in text
from PDFs. Whether to undo them (NFKC for ligatures, dropping U+00AD) must be decided
before step 6, since changing the normalization means reading every document again.
