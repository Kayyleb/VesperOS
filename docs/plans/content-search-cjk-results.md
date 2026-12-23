# Content search in Chinese, Japanese, Korean and Thai: results

The test the owner approved before more of document search is built
(`docs/plans/content-search.md`): do pairs of letters fix what step 1a found
(`docs/plans/content-search-1a-results.md`)? Run on 2026-12-22 on a Mac (Apple M2 Pro,
macOS 27.2, its SQLite 3.54.0, warm cache), not on trixie.

**Result: yes.** Every query of two letters or more was found, in at most 5.3 ms at the 95th
percentile (10.5 ms for a number followed by one letter), with no false matches in the
samples. The file is 4% smaller, and text in other scripts is as fast and as large as
before. The price: these languages are indexed at 40 to 70% of the old speed, and deleting
texts takes about 40% longer. Pairs are built into `content.rs` (index schema 2).

## What the task said, and what was so

The task described the old index as treating a whole run of these letters as one token, so
that phrases inside it couldn't be found. That isn't how it worked. Each letter was a
token already, and a query a phrase of them; without a time limit nearly every phrase was
found. What was wrong:

- **Time.** A phrase of single letters reads the long lists of common letters. What isn't
  read by the deadline isn't found. On this Mac that was rarer than the reviews of step 1a
  saw on other machines: only Thai phrases of 8 letters were lost in the whole index (17%
  of runs), though many others came close to the deadline.
- **Bugs that no time limit explains:** a Latin word or number right after a Chinese or
  Japanese letter was joined to it and never found (`Excel` in `来自Excel模板`); Korean words
  of two syllables weren't searched, and words inside compounds or before an ending weren't
  found; half-width Katakana and full-width Latin didn't match the ordinary letters; a Thai
  word wasn't found while its last tone mark was still missing.
- **False matches:** a phrase was found across a comma or a full stop.

## Method

**Recall:** 22 short documents (`src/vesper-search/tests/content_cjk.rs`) in simplified and
traditional Chinese, Japanese, Korean, Thai and, as controls, English, French and Russian:
a lease, a recipe, minutes, a sales report and the like, written for this test. Some have
lines cut inside words, half-width Katakana, full-width Latin, Latin words among the
letters, or zero-width spaces between Thai words. Each query lists the documents it must
find, and any other is a false match. No time limit.

**Speed and size:** generated text (`src/vesper-search/examples/corpus/mod.rs`): 80 to 200
common words of each language written by hand, then a tail of 40,000 to 60,000 made-up
compounds, drawn with Zipf-Mandelbrot weights. Sizes are log-uniform from 1 KiB to 1 MiB, as in
step 1a. Queries are pieces of random documents, so each has a match.

| Language | Share of all letters taken by the most frequent 1 / 10 / 100 / 1,000 |
|---|---|
| Chinese | 3.1 / 18 / 50 / 88% |
| Japanese | 2.7 / 18 / 65 / 94% |
| Thai (marks counted as letters) | 6.5 / 44 / 100 / 100% |
| Korean | 5.6 / 29 / 90 / 100% |

For Chinese that is near what is usually given for real text (the first character about 4%,
the first 1,000 about 90%; from memory, not checked against a source).

1. `examples/cjk-bench.rs` compares four ways to index, on the 2,700 documents (377 MiB) in
   these languages out of 10,000. One table per language, without the text.
2. `tools/content-bench.sh` runs the whole index, old code and new, on the same 10,000
   documents in all languages.

## Found, before and after

Documents found of those expected, for queries of 2 / 3 / 4 or more letters.

| Language | Before | After | False matches |
|---|---|---|---|
| Chinese, simplified | 7 of 7, 3 of 3, 3 of 6 | 7 of 7, 3 of 3, 6 of 6 | 2, now 0 |
| Chinese, traditional | 3 of 3, 2 of 2, 2 of 2 | the same | 0 |
| Japanese | 5 of 5, 5 of 7, 4 of 8 | 5 of 5, 7 of 7, 8 of 8 | 0 |
| Korean | 0 of 4, 1 of 2, 3 of 4 | 4 of 4, 2 of 2, 4 of 4 | 0 |
| Thai | 3 of 3, 2 of 2, 7 of 8 | 3 of 3, 2 of 2, 8 of 8 | 0 |
| Latin and Cyrillic | 7 of 7 | 7 of 7 | 0 |

One letter alone finds nothing, before and after (below).

## Four ways to index, compared

- **Single letters:** the old way; a query is a phrase.
- **Pairs, triples:** overlapping groups (`東京都`: `東京 京都 都`), split before FTS5.
- **Trigram:** FTS5's own tokenizer.

| | Index, bytes per byte of text: Chinese / Japanese / Thai / Korean | Indexing |
|---|---|---|
| Single letters | 0.57 / 0.54 / 0.37 / 0.51 | 20 MiB/s |
| **Pairs** | 1.23 / 1.09 / 0.92 / 0.64 | 8 MiB/s |
| Triples | 4.17 / 3.74 / 1.74 / 1.15 | 3 MiB/s |
| Trigram | 4.78 / 4.38 / 1.80 / 2.51 | 2 MiB/s |

Code was being compiled during part of this run, so the indexing speeds are rough.

Ranked search without a limit, median / p95 ms, and what was found within 15 + 30 ms:

| Letters | Single letters | Pairs | Triples | Trigram |
|---|---|---|---|---|
| Chinese, 2 | 4.7 / 18.7, 100% | 0.5 / 1.8, 100% | 1.3 / 13.3, 100% | 0% |
| Chinese, 4 | 9.4 / 19.0, 100% | 0.2 / 0.6, 100% | 0.1 / 0.2, 100% | 0.1 / 0.2, 100% |
| Chinese, 8 | 13.4 / 27.7, 95% | 0.3 / 0.5, 100% | 0.3 / 0.3, 100% | 0.3 / 0.4, 100% |
| Japanese, 2 | 5.0 / 12.8, 100% | 0.3 / 0.6, 100% | 1.5 / 6.5, 100% | 0% |
| Japanese, 8 | 13.3 / 27.4, 100% | 0.3 / 0.7, 100% | 0.2 / 0.3, 100% | 0.3 / 0.3, 100% |
| Thai, 2 | 9.3 / 20.3, 100% | 0.5 / 1.2, 100% | 1.8 / 6.0, 100% | 37% |
| Thai, 6 | 17.2 / 30.7, 99% | 0.5 / 3.4, 100% | 0.2 / 1.1, 100% | 0.3 / 1.4, 100% |
| Thai, 8 | 22.5 / 33.9, 100% | 0.6 / 1.6, 100% | 0.3 / 0.5, 100% | 0.3 / 1.9, 100% |
| Korean, 2 | whole words only, 57% | 0.3 / 1.8, 100% | 0.8 / 2.7, 100% | 0% |
| Korean, 4 | whole words only, 15% | 0.3 / 2.1, 100% | 0.2 / 0.6, 100% | 0.2 / 1.4, 100% |

Pairs win: triples and trigram are two to four times the size and slower for the commonest
query, a word of two letters, which trigram can't find at all.

**One letter alone** is the start of every pair it begins: 11 (Chinese), 14 (Japanese), 72
(Thai) and 16 ms (Korean) at the median and up to 163 ms, so 8 to 55% found nothing within
the budget. It stays unsearched, as before.

## The whole index, before and after

10,000 documents, 1,438 MiB, `prefix='3'`, old code then new, nothing else running. 23% of
the text is Chinese, Japanese or Thai and 4% Korean, now with numbers and Latin words among
the Chinese, Japanese and Thai letters.

| | Before | After |
|---|---|---|
| `content.sqlite` | 2,604 MiB (1.81 per MiB of text) | 2,509 MiB (1.74) |
| of which text | 1,739 | 1,447 |
| of which index | 859 | 1,054 |
| Indexing (`put_text`), all | 32.6 MiB/s | 26.3 MiB/s |
| Chinese / Japanese / Thai / Korean | 29 / 28 / 29 / 34 | 20 / 18 / 11 / 18 |
| Deleting 1,000 texts (re-key) | 288 s | 412 s |

The index grows by 23%, but the text is stored once as it was written, without the
separators that doubled these scripts' text.

Ranked search without a limit, median / p95 ms, and what was found within 30 ms:

| Query | Before | After |
|---|---|---|
| Chinese, common words of 2 letters | 21.4 / 29.6, 100% (80% not ranked) | 2.6 / 3.6, 100% |
| Chinese, 2 letters | 6.8 / 25.8, 100% | 0.2 / 1.4, 100% |
| Chinese, 4 letters | 7.5 / 18.3, 100% | 0.2 / 0.9, 100% |
| Chinese, 8 letters | 12.7 / 30.7, 100% | 0.3 / 0.3, 100% |
| `2026年`, `Excel的` and the like | never found | 3.1 / 10.5, 100% |
| Japanese, 2 letters | 3.8 / 8.1, 100% | 0.4 / 0.8, 100% |
| Japanese, 8 letters | 14.3 / 19.5, 100% | 0.3 / 0.7, 100% |
| Thai, 2 letters | 10.5 / 22.6, 100% | 1.0 / 4.1, 100% |
| Thai, 8 letters | 21.6 / 41.8, 83% | 1.1 / 5.3, 100% |
| Korean, 2 letters | not searched | 0.3 / 1.9, 100% |
| Korean, 4 letters | 0.1 / 0.5, 30% | 0.5 / 3.6, 100% |

Search plus snippets within 30 ms: 8.1 / 28.5 ms, was 14.4 / 30.1, and every result got its
snippet (was 90%).

**Latin, Cyrillic, Greek and Devanagari are unchanged.** Text without any letter indexed in
pairs goes to FTS5 exactly as before. On 1,500 documents in those scripts only (223 MiB),
old and new twice each: 383 MiB of file each time, 34.1 and 34.2 MiB/s before, 33.7 and 33.6
after, and the same query times within 0.05 ms. In the mixed corpus their queries take about
the same too; a rare word takes 0.25 ms instead of 0.16, since the shared index is larger.

## What was built, and why

- **Pairs made before FTS5 sees the text**, not a tokenizer of our own: rusqlite has no FTS5
  tokenizer API, so it would be unsafe code reading untrusted text, and every program that
  opens the file would need it.
- **The text in its own table** (`bodies`), the FTS5 table without it (contentless). Snippets
  are cut from the text as it was written. To take a text out, FTS5 must get the same words
  again; so an index made with another schema or other Unicode versions is made again, and
  so is one with words whose text is lost.
- **Marks stay on their letter** (Thai vowels and tones). The last pair of a Thai, Lao, Khmer
  or Myanmar query is a prefix, so a word is found before its last mark is typed.
- **A run goes on over one line end** and over characters without width, since lines are cut
  inside words; not over spaces, punctuation or, in Korean, a line end.
- **One letter alone** in a longer query (`東京 の`) is left out until the next one is typed.
  The first letter after a word or number is also indexed alone, so `2026年` is fast.
- **Widths:** full-width Latin and half-width Katakana become ordinary letters, in the index
  only. Nothing else of NFKC, so the question about PDFs (ligatures, soft hyphens) in
  step 1a's results stays open.
- **Hangul in pairs too**, so nouns are found inside compounds and before endings.
- No new crates.

## Limits

- **No native speaker has checked** the samples or the word lists.
- **The large corpus is generated.** Its words don't follow each other for a reason, there are
  no topics or names, and its rare words are random, which makes more different pairs than
  real text has. Real text wasn't used: a run on public Wikipedia text and a build of
  trixie's SQLite 3.46.1 weren't permitted in this session.
- **Speed was not measured on trixie,** nor on amd64, slow cores or a cold cache. All the
  crate's tests pass there (arm64 VM, SQLite 3.46.1, Rust 1.85.1), the one for deleted text
  leaving nothing in the file included.
- **Deleting is slow in a large index**, before and now: about 0.3 s per text then, 0.4 s
  now, at 1.4 GiB of text. Step 2a should measure it with many changed files, and step 2b's
  eviction depends on it.
- **No longer found:** a word written with spaces between its letters (`東　京`), which
  the old index found because it ignored spaces and punctuation.
- **Not matched:** simplified with traditional characters, Hiragana with Katakana, a Korean
  syllable still being composed. The end of one word and the start of the next can match (`京都` in
  `東京都`), as in any substring search.
- Lao, Khmer and Myanmar are indexed the same way and weren't tested.

## Recommendation

Keep pairs, and build step 2a on schema 2. Run step 3's hit rate gate with Chinese, Japanese,
Korean and Thai phrases on the slow machine, and ask native speakers to try it before it is
switched on for anyone.
