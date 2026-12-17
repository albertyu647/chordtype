"""Replay recorded practice rounds through the chord-shape rule the app uses.

Usage: python3 analysis/sim.py [trainer/data/rounds.jsonl] [--features]

Reports how many chord-round recordings the rule accepts and which groups of keys in
normal-typing rounds it would wrongly turn into chords. --features prints the timing of
every multi-key group, which is what the thresholds were picked from.
"""
import json, sys
from pathlib import Path

args = [a for a in sys.argv[1:] if not a.startswith("--")]
path = Path(args[0]) if args else Path(__file__).resolve().parent.parent / "trainer/data/rounds.jsonl"
rounds = [json.loads(l) for l in open(path)]

# Same numbers as ChordTyper (Sources/Typer.swift), in milliseconds.
HOLD_TOGETHER, RELEASE_SPREAD, TWO_KEY_SPREAD, TWO_KEY_HOLD = 60, 60, 25, 60


def presses(events):
    """Letter presses as [down, up, letter]; None marks a space or other non-letter key."""
    out, open_ = [], {}
    for e in events:
        if e.get("r"):
            continue
        letter = len(e["key"]) == 1 and e["key"].isalpha()
        if e["e"] == "d":
            if letter:
                open_[e["code"]] = len(out)
                out.append([e["t"], None, e["key"].lower()])
            else:
                out.append(None)
        elif letter and e["code"] in open_:
            out[open_.pop(e["code"])][1] = e["t"]
    return out


def groups(ps):
    """Letters pressed until every key is up again, split at non-letter keys."""
    gs, cur, end = [], [], -1
    for p in ps:
        if p is None or p[1] is None:
            if p is None and cur:
                gs.append(cur); cur, end = [], -1
            continue
        if cur and p[0] < end:
            cur.append(p); end = max(end, p[1])
        else:
            if cur:
                gs.append(cur)
            cur, end = [p], p[1]
    if cur:
        gs.append(cur)
    return gs


def longest_held(g, k):
    edges = sorted([(p[0], 1) for p in g] + [(p[1], -1) for p in g], key=lambda x: (x[0], x[1]))
    held, start, best = 0, None, 0
    for t, d in edges:
        held += d
        if held >= k and start is None:
            start = t
        if held < k and start is not None:
            best, start = max(best, t - start), None
    return best


def chord_shaped(g):
    downs, ups = sorted(p[0] for p in g), sorted(p[1] for p in g)
    overlap = ups[0] - downs[-1]
    if len(g) == 2:
        return downs[1] - downs[0] <= TWO_KEY_SPREAD and overlap >= TWO_KEY_HOLD
    if len(g) >= 3 and overlap >= -5 and ups[-1] - ups[0] <= RELEASE_SPREAD:
        return True
    return len(g) >= 3 and longest_held(g, 3) >= HOLD_TOGETHER


hits, misses, false = [], [], []
for r in rounds:
    gs = [g for g in groups(presses(r.get("events", []))) if len(g) >= 2]
    if r["kind"] == "chord":
        (hits if any(chord_shaped(g) for g in gs) else misses).append(r["target"])
    elif r["kind"] == "normal":
        false += ["".join(p[2] for p in g) for g in gs if chord_shaped(g)]
    if "--features" in sys.argv and r["kind"] in ("chord", "normal"):
        for g in gs:
            downs, ups = sorted(p[0] for p in g), sorted(p[1] for p in g)
            print(f"{r['kind'][0].upper()} {''.join(p[2] for p in g):8} keys={len(g)} "
                  f"held3={longest_held(g, 3):4} overlap={ups[0] - downs[-1]:5} release={ups[-1] - ups[0]:4} "
                  f"chord={chord_shaped(g)}")

print(f"chord rounds accepted: {len(hits)}/{len(hits) + len(misses)}  missed: {misses}")
print(f"normal typing turned into chords: {len(false)}  {false}")
