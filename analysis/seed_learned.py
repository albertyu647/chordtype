"""Teach ChordType the letters you actually produce for each practice word.

Usage: python3 analysis/seed_learned.py [trainer/data/rounds.jsonl]

Reads the chord and keyboard-check rounds and writes picks into
~/Library/Application Support/ChordType/learned.json, which gives that word a big boost
for that exact letter set (the same thing pressing Tab to pick a word does).
Letter sets claimed by two different words are skipped. Quit ChordType before running, reopen after.
"""
import collections, json, sys
from pathlib import Path

ROUNDS = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / "trainer/data/rounds.jsonl"
LEARNED = Path.home() / "Library/Application Support/ChordType/learned.json"


def mask(s):
    return sum(1 << (ord(c) - 97) for c in set(s) if "a" <= c <= "z")


claims = collections.defaultdict(set)
for line in open(ROUNDS):
    r = json.loads(line)
    if r["kind"] == "chord":
        letters = r["letters"]
    elif r["kind"] == "kb":
        letters = "".join(e["key"].lower() for e in r["events"] if e["e"] == "d" and len(e["key"]) == 1)
    else:
        continue
    letters = "".join(dict.fromkeys(letters))
    if len(letters) >= 2 and set(letters) <= set(r["target"]):
        claims[letters].add(r["target"])

by_mask = collections.defaultdict(set)
for letters, words in claims.items():
    by_mask[mask(letters)] |= words

learned = json.loads(LEARNED.read_text()) if LEARNED.exists() else {}
for m, words in sorted(by_mask.items()):
    if len(words) != 1:
        print("skip (ambiguous)", sorted(words))
        continue
    w = next(iter(words))
    learned.setdefault(str(m), {})[w] = max(learned.get(str(m), {}).get(w, 0), 2)
    print("learned", [l for l in claims if mask(l) == m], "->", w)
LEARNED.parent.mkdir(parents=True, exist_ok=True)
LEARNED.write_text(json.dumps(learned))
