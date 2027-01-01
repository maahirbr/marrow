#!/usr/bin/env python3
"""Scores the analysis on the samples that ship with GarageBand and Logic, whose names give the note or drum.

Reads them only. Needs a built probe: `blood build --release -o build/probe`, then
`python3 tools/score_apple.py build/probe`. Takes under a minute.
"""
import collections, concurrent.futures, math, os, random, re, subprocess, sys, tempfile

ROOTS = ["/Library/Application Support/GarageBand", "/Library/Application Support/Logic", "/Library/Audio/Apple Loops"]
STEP = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}
DRUMS = ["kick", "snare", "hat", "clap", "tom", "ride", "crash", "cowbell", "conga", "shaker", "rim"]
TUNES = ["bass", "drone", "pitched-hit", "tone"]
LOOPS = ["Beat", "Break", "Topper", "Bass", "Piano", "Guitar", "Synth"]


def label(path):
    base = os.path.splitext(os.path.basename(path))[0]
    m = re.search(r"[ _]([A-G])([#b]?)(-?\d)$", base)
    if m:
        return "note", STEP[m[1]] + {"#": 1, "b": -1, "": 0}[m[2]] + 12 * int(m[3])
    if "Ultrabeat" in path:
        return "drum", next((d for d in DRUMS if d in base.lower()), "other")
    if "Apple Loops" in path:
        return "loop", next((k for k in LOOPS if k in base), "other")
    return None, None


def main(probe):
    found = collections.defaultdict(list)
    for root in ROOTS:
        for folder, _, names in os.walk(root):
            for n in names:
                if n.lower().endswith((".wav", ".aif", ".aiff", ".caf")):
                    kind, what = label(os.path.join(folder, n))
                    if kind:
                        found[kind].append((os.path.join(folder, n), what))
    random.seed(1)
    picked = {}
    with tempfile.TemporaryDirectory() as tmp, concurrent.futures.ThreadPoolExecutor(6) as ex:
        jobs = []
        for kind, most in (("note", 400), ("drum", 300), ("loop", 200)):
            files = sorted(found[kind])
            for src, what in random.sample(files, min(most, len(files))):
                out = f"{tmp}/{len(jobs)}.wav"
                picked[out] = (kind, what, src)
                jobs.append(ex.submit(subprocess.run, ["afconvert", "-f", "WAVE", "-d", "LEF32@48000", "-c", "2", src, out], capture_output=True))
        concurrent.futures.wait(jobs)
        ready = [p for p in picked if os.path.exists(p)]
        lines = subprocess.run([probe] + ready, capture_output=True, text=True, check=True).stdout.splitlines()
    head = lines[0].split("\t")
    rows = [dict(zip(head, l.split("\t"))) for l in lines[1:] if l.count("\t") > 5]
    print(f"{len(picked)} picked, {len(ready)} converted, {len(rows)} read")
    notes, roles, wrong = collections.Counter(), collections.defaultdict(collections.Counter), []
    for r in rows:
        kind, what, src = picked[r["file"]]
        if kind != "note":
            roles[f"{kind} {what}"][r["role"]] += 1
        elif r["pitched"] != "true":
            notes["not pitched"] += 1
        else:
            heard = 69 + 12 * math.log2(float(r["hz"]) / 440)
            # Libraries disagree on whether middle C is C3 or C4, so either is right.
            off = min((heard - what - o for o in (12, 24)), key=abs)
            octave = abs(off - 12 * round(off / 12)) < 0.6
            notes["right" if abs(off) < 0.6 else "octave" if octave else "wrong"] += 1
            if not octave:
                wrong.append(f"  {off:+.1f} semitones: {os.path.basename(src)}")
    print("notes", dict(notes), *wrong, sep="\n")
    for kind, whats in (("drum", None), ("loop", ("Beat", "Break", "Topper"))):
        sets = [v for k, v in roles.items() if k.startswith(kind) and (not whats or k.split()[1] in whats)]
        print(f"{kind}s of drums that would be tuned: {sum(c[r] for c in sets for r in TUNES)} of {sum(sum(c.values()) for c in sets)}")
    for k in sorted(roles):
        print(k, dict(roles[k].most_common()))


main(sys.argv[1])
