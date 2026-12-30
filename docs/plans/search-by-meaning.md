# Plan: search by meaning

Status: draft v3, 2026-12-30. Issue #197. v2 took up an independent critique of v1, whose second file beside the
text index was the cause of most ways to go wrong; v3 takes up a second one, with the code of the text index in
hand.

Finds documents by what they are about, not only by their words: "end the lease" finds the letter that
says "I am giving notice on the apartment", in another language too. It uses the small embedding model of
[the AI plan](M4-ai.md), the texts of [search inside documents](content-search.md), and nothing else.

## What it does for people

- **Nobody has to switch it on by itself.** It works when AI is on (`vesper-ai choose`) and search inside
  documents is on, which both are off until somebody chooses them. `ctl meaning off` and a switch in Settings
  leave it out, and the page where AI is chosen names it.
- **In the launcher,** for two words or more, a row "Search by meaning: …" stands below the results (above "Ask
  AI"). Going there and pressing Enter shows up to five documents, each with the passage that fits best. Typing never
  starts it: the model takes about 1 GB of memory and a few seconds to load, so somebody has to want it.
- **Search by words stays as it is,** in speed too, and goes on when AI is off.
- **Turning AI off deletes its data.** So does turning off search inside documents.

## Measured before planning (2026-12-30, 4 cores of a test machine, no graphics card)

Qwen3-Embedding-0.6B (Q8), 59 passages of about 370 tokens, English and German, and 15 questions in other
words or the other language than their document. A small trial, not a test of quality:

| | |
|---|---|
| Passages | 0.9 a second (340 tokens a second) |
| One question, model loaded | 11 ms; loading 1.1 s from a warm disk cache |
| Memory | 0.94 GB, 0.3 GB more than the file |
| Right document first, 1,024 numbers each | 14 of 15 |
| 256 numbers of one byte | 14 of 15 without an instruction before the question, 13 with |
| 128 / 64 numbers of one byte | 11 / 11 of 15 |
| Similarity of the right document | 0.40 to 0.69 |
| Similarity of the best wrong one | 0.33 to 0.45 |

So: **256 numbers of one byte each,** and no similarity that tells "found" from "nothing there". The words must
say so: "Closest in meaning", not "Results".

**It takes long:** at that speed 10,000 passages (3,000 short documents, say) need three hours, 200,000 need 62,
and only the hours count when the computer is plugged in and nobody uses it.
So the newest documents come first, and an answer says how many of them are done.

## Parts

Each is a pull request that does something by itself, or changes nothing yet that anybody sees.

1. `vesper-ai-serve` keeps a memory reserve of its own for the embedding model: 400 MiB beside the weights instead of
   1 GiB, so 5 GiB of free memory are needed instead of 5.6. With this plan.
2. **Deleting, before there is anything to delete:** the table, every way it goes, the setting, `ctl meaning on|off|forget`,
   and `vesper-ai choose off`.
3. **Filling it:** cutting texts, talking to the model, the work in the background, the status, `ctl meaning now`.
4. **Asking** on the bus and in the terminal.
5. **The launcher's row.**
6. **Settings,** the test with 1,000 documents, and the file in `/usr/share/vesper/ai/uses`, so that Welcome and Settings
   offer AI to everybody.

## The table

`vectors(id, parts)` in the text index, `content.sqlite`: the document's number (`docs.id`, never used twice in one
index), and 256 bytes for each passage. Not in a file of its own: there would be a second one to delete in
every place where the text index goes (off, reset, without a daemon, a damaged index), a second WAL, and the crash
between the two. In the same file, a document's vectors go in the transaction in which its text goes
(`delete_text_row`), overwritten (`secure_delete`), and the checkpoints that empty the WAL are there already. A trigger in
the file deletes them with a document's row, whoever deletes that: an older version of vesper-search opens this
index too, and knows nothing of them. What it left all the same goes when the index is opened.

- Vectors give something away of a text, so they are treated like the text.
- Only the writer writes it. It is made when an index without it is opened: a new schema version would have every
  document read again. If that fails (a full disk), search by words goes on without it.
- `meta` says what made the vectors: the way of cutting, and the model's file. If one is another now, all vectors go.
  The server doesn't tell its file; `current.json` in the folder of the models does. `meta` holds whole numbers only, and
  takes anything else for damage, so it is the first 12 hex digits of the file's name, as a number.
- The size limit of the text index counts them too: 51 MB for 200,000 passages, the most there may be. **They never push a
  text out:** nothing is added while the index is full, or so near it that the next document would have to make
  room. At 200,000 passages the oldest documents' vectors make room for a new one's.

**What was planned apart** (`M4-ai.md`: "AI data is stored apart from the document text index") was meant to keep
text search working when AI goes. A table of its own does that too.

**All of it goes when:**

- the text index goes, whatever the reason;
- `ctl meaning off`;
- **AI is off.** It is on if `sockets.target.wants/vesper-ai.socket` is in the person's systemd folder and
  `vesper-ai-serve` is installed. A socket that is only missing now (after the login, during an update) deletes nothing.
  - `vesper-ai choose off` stops and disables the socket first, then calls `vesper-search ctl meaning forget`, which ends
    what is under way, deletes, empties the WAL and only then answers. Without a daemon it does that itself, under the
    writer's lock, as `ctl forget-opens` does. Without `vesper-search` there is nothing to delete. If it fails, that is kept
    where `vesper-ai state` finds it, or Settings would show that all is well.
  - Deleted a few hundred documents at a time, the WAL emptied in between: in one go it would grow by as much as is
    deleted, which a full disk hasn't got.
  - It says that it is done only if the WAL is empty. A question being answered ends first, as it would keep that from
    happening. If the daemon has closed the text index after an error, it opens the file for this alone; one that is
    damaged is deleted whole. No text index is ever made to delete from it.
  - The daemon looks itself when it starts, before each pass, and once a day, for a socket disabled by hand or a
    package that was removed.

## Filling it

As documents are read (`reading.rs`): the writer picks one document at a time and hands its text to a thread that has no
index, only the text and the socket `vesper-ai/embedding.sock`; what comes back is stored if it is the last task's
number and the document is still there. A text index that was made again numbers its documents from 1, so a new one
starts a new count, and late answers are dropped.

- **Passages:** 1,500 characters or 1,900 bytes, whichever comes first, cut at the end of a paragraph, a sentence or a word, with 150
  characters of the one before; the first 32 of a document (some 20 pages). A token is at least a byte, so none is too long
  for the model's 2,048 (to be checked with every script). Cutting again finds the same places, so they aren't stored.
- **Which documents:** letters, books, notes, web pages and PDFs. Of the plain-text files only text, Markdown and the like:
  thousands of source files would push everything else out, and this model catches their meaning badly. Newest first.
- **When:** on AC power with nobody at the computer, after all reading is done. The thread's own work has the lowest priority, the model's that of
  `vesper-ai.service` (`Nice=10`), which it has for everybody. After a pass the next one
  begins an hour later at the earliest, so that a note changed now and then doesn't load the model each time.
- **Stopped within two seconds** by a key, the battery, `ctl`, a changed setting, a question, or the end of the daemon: the
  connection is cut from outside, and what was done of the document is thrown away. The thread looks once more right after
  connecting, so that a stop in between isn't lost.
- **If the model can't be had** (`low_memory`, `no_model`, `failed`): again after ten minutes, doubled up to an hour. An
  answer that breaks off is asked once more, which gives the reason.
- It can keep "Ask AI" from its memory for as long as a passage takes: a question to the language model finds
  somebody connected here, and is told `low_memory`. To be measured in part 3; if it happens, that request waits.

## Asking

`Meaning(question) → state, results, done, of` on `org.vesper.Search`; not for sandboxed apps, as it shows what is in documents. It
answers after ten seconds at the latest. `state` is `done`, `waiting` (the model is loading: ask again with the
same question), `off`, `none` (no document is done yet), `low_memory`, `no_model` or `failed`. A new question ends the one
before. It is asked at once, whatever failed in the background before.

1. The question (its first 500 characters) becomes a vector. A passage under way is cut off for it.
2. All vectors are compared, on a thread and with a connection of their own. The `Gate` of the search by words is held
   during each search, which must not wait, so there is a second one; the writer then closes both before it lets go of
   the file, and hears of damage from both (today a store knows one gate). 200,000 took 21 ms on a fast computer; no special index is
   needed.
3. The best passage counts for its document. Shown is only what a search by words would show too: the document still has its file
   (`entry` is NULL as soon as the daemon has seen the change, two seconds later at most, long before the row goes), the
   index belongs to these names, and the rules allow the file now. As at most five are shown, each file is looked at once
   more: one that isn't the one that was read is left out.
4. Up to five, and none that is much further away than the best; how much, the test in part 6 decides. With path, name and the start of
   the passage, unless the setting hides the text of documents (`content_snippets`).

In the terminal: `vesper-search meaning "end the lease"`.

**The passage is somebody's document:** shown as plain text, never as Markdown or HTML.

## What isn't needed

No new right for `vesper-search.service` (it may use Unix sockets already, and its home folder is read-only), and no new
crates: HTTP over a Unix socket is a few lines, and the server hands out vectors as base64.

## Tested by

- A stand-in for the model's server (as for `vesper-ai-ask`), in Rust: replies in pieces, errors 503 and 400, a
  reply that never ends, one that is too long, a connection cut in the middle.
- Cutting: every script, no letter lost or cut in half, the same places each time, a text without any space.
- Deleting: after each of the ways above, with and without a daemon, no row and none of its bytes is left in the index or its
  WAL. A changed, moved or excluded document is never shown. A late answer never lands on
  another document.
- On Debian with the real model: battery and a key press stop it within two seconds; words are as fast while it works;
  no AI process with AI off.
- **Before AI is offered for it (part 6):** 1,000 documents with 60 questions written down beforehand, several
  languages, against search by words. It has to put the right document among the first five for at least 48 of them, and
  it decides how far from the best a result may be.

## Not in it

Photos; a graphics card for the index; mixing these results with those by words (they need another scale);
answering questions from documents (that is the language model's, and needs its own look at what a hostile document can do).
