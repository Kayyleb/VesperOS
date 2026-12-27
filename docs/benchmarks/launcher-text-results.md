# Documents in the launcher: measurement results

The measurement that step 3 of `docs/plans/content-search.md` (#116) asks for: how long the launcher
waits for an answer with search inside documents on, and how often a document is shown that has what
was typed. Run on 2026-12-27 on the trixie dev VM (arm64, 4 vCPUs, 4 GB) with
`tools/bench/launcher-bench.sh`.

**Documents:** the 10,000 generated ones of `content-search-1a-results.md` (1.4 GB, 11 languages), as
files, read by the service itself; its index has 2.5 GB, more than fits in memory with the rest. The
size limit was raised for it: with the usual 1 GiB there is less to search.

**Queries:** 500 in each setting, a hundred of each kind, asked over D-Bus as KRunner does. Each is
taken from a document, so there is always one to show. **Cold** means that the computer's file cache
is emptied before each query. **Half speed** means two processors that together get the time of one.

| Setting | Median, ms | 95%, ms | Slowest, ms | Shows a document |
|---|---|---|---|---|
| Four processors, warm | 9.3 | 30.4 | 31.4 | 500 of 500 |
| Four processors, cold | 18.8 | 31.1 | 32.1 | 499 of 500 |
| Two at half speed, warm | 15.7 | 31.0 | 33.0 | 500 of 500 |
| Two at half speed, cold | 18.5 | 31.2 | 32.6 | 500 of 500 |

The limits were 25 ms for the median, 50 ms for 95%, and a document for at least 95% of the queries.

The setting that the plan names, two slow processors and a cold cache, by kind of query:

| Query | How many | Median, ms | 95%, ms | Slowest, ms | Shows a document | With its text |
|---|---|---|---|---|---|---|
| a word | 100 | 19.0 | 30.8 | 32.1 | 100% | 100% |
| the first 3 letters of a word | 100 | 30.5 | 31.6 | 31.7 | 100% | 100% |
| two words | 100 | 20.6 | 31.5 | 32.6 | 100% | 100% |
| a rare word | 100 | 7.1 | 22.1 | 31.2 | 100% | 100% |
| 2 to 6 letters, Chinese to Korean | 100 | 17.3 | 30.9 | 31.3 | 100% | 100% |
| **all** | 500 | 18.5 | 31.2 | 32.6 | 100% | 100% |

- **No answer takes much longer than 30 ms,** as the reply doesn't wait longer for the text. The names
  alone are there sooner, but KRunner takes one reply per query.
- **The first 3 letters of a word** often take all of that time with a cold cache: thousands of
  documents match. What is shown then are matches, not always the best ones.
- **Not measured:** amd64, which the plan asks for, and real hardware.
- **A first run found less** because the tool cut words in the middle: Hindi and Thai ones within a
  letter, which is typed only on the way to the whole one, and the rare word at its number. It takes
  whole words and letters now. Halves of letters weren't measured again.
