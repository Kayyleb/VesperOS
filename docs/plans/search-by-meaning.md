# Plan: search by meaning

Status: draft v1, 2026-12-30, before any code. Issue #197.

Finds documents by what they are about, not only by their words: "end the lease" finds the letter that
says "I am giving notice on the apartment", in another language too. It uses the small embedding model of
[the AI plan](M4-ai.md), the texts of [search inside documents](content-search.md), and nothing else.

## What it does for people

- **Nobody has to switch it on by itself.** It works when AI is on (`vesper-ai choose`) and search inside
  documents is on. Settings shows a switch to leave it out (part 3).
- **In the launcher** a row "Search by meaning: …" stands below the results (above "Ask AI"). Going there
  and pressing Enter shows up to eight documents, each with the passage that fits best. Typing never starts
  it: the model takes about 1 GB of memory and a few seconds to load, so somebody has to want it.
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

So: **256 numbers of one byte each,** and no similarity that tells "found" from "nothing there" for sure.
The words must say so: "Closest in meaning", not "Results".

## Parts

1. **The index** (this plan, mostly): `vesper-search` turns texts into vectors in the background, deletes
   them again, and answers questions on the bus and in the terminal.
2. **The launcher's row.**
3. **Settings:** the switch, how far it is; and the file in `/usr/share/vesper/ai/uses`, so that Welcome and
   Settings offer AI to everybody. That one waits for a test with more documents (below).

## The index

**Where:** in the daemon of `vesper-search`. It has the texts, knows what may be read, and lets nobody else
at them. It never loads a model itself: it asks `vesper-ai/embedding.sock` in the person's runtime folder.

**A thread of its own** ("meaning") has the file `meaning.sqlite`, beside the text index; no other opens it.
It reads the texts through the same gate as the search thread (`text_search::Gate`), with short reads, so
the writer can always close it. It may wait for the model for a minute without holding up names, words or
deletions.

**What it stores:**

- `meta`: schema version, the version of how texts are cut, the model's name, and the text index's birth
  mark: a random number that each text index gets when it is made. If one of them differs, the file is made
  again: a new text index numbers its documents from 1.
- `docs(id, parts)`: the document's number in the text index (`docs.id`, never used twice in one index), and
  256 bytes for each of its passages. No text, no path. Vectors do give something away of a text, so they are
  treated like the text: file mode 0600, `secure_delete`, no trace in logs.

**Passages:** 1,500 characters, cut at the end of a paragraph, a sentence or a word, with 150 of the one
before; the first 32 of a document (some 20 pages). A passage that is too long for the model (scripts with
several tokens a letter) is halved and tried once more. The passage's place isn't stored: cutting again finds it.

**Which documents:** letters, books, notes, web pages and PDFs. Of the plain-text files only text, Markdown
and the like: thousands of source files would push everything else out, and their meaning is poorly caught by
this model. Newest first, up to 200,000 passages (51 MB); beyond that the oldest have none.

**When:** as reading documents: on AC power with nobody at the computer, at the lowest priority, stopped within
two seconds. Then the connection is cut, and what was done of the document is thrown away. After a pass the next
one begins an hour later at the earliest, so that a note changed now and then doesn't load the model each time.
`vesper-search ctl meaning now` does it at once.
If the model can't be had (`low_memory`, `no_model`, `failed`): again after ten minutes, doubled up to a day.

**Deleting:**

- A document that changed or went loses its row in the text index. The thread is told, and deletes every row
  whose number is no longer there. Until then no answer shows it: answers are joined with the text index.
- Search inside documents turned off, or a folder left out: the same way, and `ctl content off` only says that
  it is done once `meaning.sqlite` is gone too.
- **AI turned off:** `vesper-ai choose off` calls `vesper-search ctl meaning forget`, which deletes the file before it
  answers; if that fails, `vesper-ai` says so. The daemon also looks when it starts and before each pass: AI is on
  if `sockets.target.wants/vesper-ai.socket` is in the person's systemd folder and the service is
  installed. If not, the file goes. A socket that is only missing now (just after the login, or during an update)
  deletes nothing.

## Asking

`Meaning(question) → state, results` on `org.vesper.Search`, for the same callers as the other methods there. It answers
after ten seconds at the latest: `done`, `waiting` (the model is loading: ask again with the same question),
`off`, `none` (nothing indexed yet), `low_memory`, `no_model`, `failed`. A new question ends the one before.

1. The question becomes a vector (the first 500 characters). Background work stops for it at once.
2. All vectors are read and compared, 200,000 in well under half a second; the best passage counts for its
   document. No special index: that would be a new dependency for a number of documents nobody has at home.
3. For the best 20: is the row still there, may the file be read, does it exist? The best eight go out, with path,
   name and the passage's first 200 characters, cut from the text index. None below a similarity of 0.30.

In the terminal: `vesper-search meaning "end the lease"`.

**The answer's text is somebody's document:** shown as plain text, never as Markdown or HTML.

## Changes elsewhere

- `vesper-ai-serve` keeps 1 GiB beside the weights for either model; for the embedding model 400 MB are enough.
  Then 5 GiB of free memory are needed instead of 5.6.
- `vesper-search.service` needs no new right: it may use Unix sockets already, and its home folder is read-only.
- No new crates: HTTP over a Unix socket is a few lines, and the server hands out vectors as base64.

## Tested by

- A stand-in for the model's server (as for `vesper-ai-ask`), in Rust: replies in pieces, errors 503 and 400, a
  reply that never ends, one that is too long, a connection cut in the middle.
- Cutting: every script, no letter lost or cut in half, the same places each time, a text without any space.
- Deleting: after each of the ways above, not one row and no byte of the file is left; also after a crash between
  the two files, and when the text index is made again.
- On Debian with the real model: battery and a key press stop it within two seconds; words are as fast while it works;
  no AI process with AI off.
- **Before AI is offered for it (part 3):** 1,000 documents with 60 questions written down beforehand, several
  languages, against search by words. It has to put the right document among the first eight for at least 50 of them,
  and that decides the lowest similarity too.

## Not in it

Photos; a graphics card for the index; mixing these results with those by words (they need another scale);
answering questions from documents (that is the language model's, and needs its own look at what a hostile document can do).
