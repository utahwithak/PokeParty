#!/usr/bin/env python3 -I
"""Per throw of ours in a replayed session (readings.jsonl), the best charge-up rating shown before its
"<our Pokémon> used <move>!" banner: NICE, GREAT or EXCELLENT (none: the rating wasn't read, or the
minigame failed). For comparing the driver's strokes with the human's.

usage: minigame_ratings.py <session folder>…"""
import json, sys, collections

RANK = {"NICE": 1, "GREAT": 2, "EXCELLENT": 3}

def ratings(folder):
    best, out, mine = 0, [], None
    for line in open(f"{folder}/readings.jsonl"):
        d = json.loads(line)
        s = d.get("snapshot") or {}
        if s.get("myName"):
            mine = s["myName"]
        for text in s.get("screenText") or []:
            word = text["text"].upper().rstrip("!I ")
            if word in RANK:
                best = max(best, RANK[word])
            elif " used " in text["text"] and mine and text["text"].lower().startswith(mine.lower()[:4]):
                # The banner is read several times while it shows: one throw per 5 s.
                if out and d["t"] - out[-1][0] < 5:
                    continue
                out.append((round(d["t"], 1), text["text"].split(" used ")[1].rstrip("!"), best))
                best = 0
    return out

for folder in sys.argv[1:]:
    rows = ratings(folder)
    counts = collections.Counter(r[2] for r in rows)
    names = {0: "none", 1: "NICE", 2: "GREAT", 3: "EXCELLENT"}
    print(f"{folder.rstrip('/').split('/')[-1]}: {len(rows)} throws · " + ", ".join(f"{names[k]} {counts[k]}" for k in (3, 2, 1, 0)))
    for t, move, r in rows:
        print(f"   {t:7.1f}s {move}: {names[r]}")
