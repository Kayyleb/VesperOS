#!/usr/bin/env python3
# launcher-bench.py: how fast the running search service answers the launcher, and how often it
# shows a document that has what was typed. Asks over D-Bus as KRunner does, one query at a time.
# Every query is taken from one of the documents, so each has at least one to show.
#
#   python3 launcher-bench.py FOLDER [--queries N] [--cold] [--seed N] [--misses]
#
# FOLDER has the documents (*.txt) the service has read. --cold empties the computer's file cache
# before each query (needs sudo without a password: use a test VM). Needs python3-dbus.
# --misses says which queries showed no document. launcher-bench.sh does all of it.
#
# Author: Kayyleb
# Created: 2026-12-27
# License: GPL-3.0-or-later
import argparse
import os
import random
import re
import subprocess
import sys
import time
import unicodedata

import dbus

# Written without spaces between words, or found by pairs of letters.
JOINED = "\u0e00-\u0e7f\u3040-\u30ff\u4e00-\u9fff\uac00-\ud7af"
# By text alone: below every result by name (runner.rs).
BY_TEXT = 0.56


def letters(text):
    """The letters of a text, each with the signs that belong to it (Hindi, Thai)."""
    out = []
    for c in text:
        if out and unicodedata.category(c).startswith("M"):
            out[-1] += c
        else:
            out.append(c)
    return out


def words(text, least):
    """Whole words of at least `least` letters."""
    spaced = re.split(r"[\s.,;:!?\u0964\u3001\u3002]+", text)
    return [w for w in spaced if w and len(letters(w)) >= least]


def word(text, rng):
    found = words(text, 4)
    return rng.choice(found) if found else None


def two_words(text, rng):
    found = words(text, 3)
    return " ".join(rng.sample(found, 2)) if len(found) > 1 else None


def beginning(text, rng):
    w = word(text, rng)
    return "".join(letters(w)[:3]) if w else None


def phrase(text, rng):
    runs = [r for r in map(letters, re.findall(f"[{JOINED}]+", text)) if len(r) > 1]
    if not runs:
        return None
    run, n = rng.choice(runs), rng.randint(2, 6)
    at = rng.randint(0, max(0, len(run) - n))
    return "".join(run[at : at + n])


def rare(text, rng):
    found = re.findall(r"zorblex\d+quand", text)
    return rng.choice(found) if found else None


KINDS = {
    "a word": (word, False),
    "the first 3 letters of a word": (beginning, False),
    "two words": (two_words, False),
    "a rare word": (rare, False),
    "2 to 6 letters, Chinese to Korean": (phrase, True),
}


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def queries(files, kind, many, rng):
    make, joined = KINDS[kind]
    found, tries = [], 0
    pool = files if kind != "a rare word" else [f for f in files if "zorblex" in read(f)]
    while pool and len(found) < many and tries < many * 40:
        tries += 1
        text = read(rng.choice(pool))
        if bool(re.search(f"[{JOINED}]", text)) != joined and kind != "a rare word":
            continue
        q = make(text, rng)
        if q:
            found.append(q)
    return found


def main():
    p = argparse.ArgumentParser()
    p.add_argument("folder")
    p.add_argument("--queries", type=int, default=100, help="of each kind")
    p.add_argument("--cold", action="store_true")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--misses", action="store_true")
    a = p.parse_args()
    files = sorted(
        os.path.join(d, n) for d, _, names in os.walk(a.folder) for n in names if n.endswith(".txt")
    )
    if not files:
        sys.exit("no documents there")
    service = dbus.SessionBus().get_object("org.vesper.Search", "/runner")
    match = service.get_dbus_method("Match", "org.kde.krunner1")
    print("| Query | How many | Median, ms | 95%, ms | Slowest, ms | Shows a document | With its text |")
    print("|---|---|---|---|---|---|---|")
    everything = []
    for kind in KINDS:
        rng = random.Random(f"{a.seed} {kind}")
        rows = []
        match("nothing at all")
        for q in queries(files, kind, a.queries, rng):
            if a.cold:
                subprocess.run(
                    ["sudo", "-n", "sh", "-c", "sync; echo 3 > /proc/sys/vm/drop_caches"], check=True
                )
            started = time.perf_counter()
            items = match(q)
            took = (time.perf_counter() - started) * 1000
            shown = [i for i in items if i[4] < BY_TEXT]
            if a.misses and not shown:
                print(f"no document for {q!r} in {took:.1f} ms", file=sys.stderr)
            rows.append((took, bool(shown), any("\u201c" in i[5]["subtext"] for i in shown)))
        everything += rows
        show(kind, rows)
    show("**all**", everything)


def show(kind, rows):
    if not rows:
        return
    times = sorted(r[0] for r in rows)
    at = lambda share: times[min(len(times) - 1, int(len(times) * share))]
    share = lambda n: f"{100 * sum(r[n] for r in rows) / len(rows):.0f}%"
    print(
        f"| {kind} | {len(rows)} | {at(0.5):.1f} | {at(0.95):.1f} | {times[-1]:.1f} "
        f"| {share(1)} | {share(2)} |",
        flush=True,
    )


main()
