#!/usr/bin/env python3
"""Scores the note Marrow hears in each slice against the notes that were really played.

    python3 tools/score_notes.py build/probe FOLDER notes.tsv

FOLDER holds 48 kHz stereo `<name>.wav`; notes.tsv has `name start end midi` lines. Both come from blood-sound,
see docs/BLOOD_SOUND.md. A reading is right when it is within 60 cents of any note sounding in the slice, in any
octave, because that is all that tuning needs. Files are split in two halves, so a threshold can be chosen on one
half and judged on the other.
"""
import collections, concurrent.futures, glob, math, os, subprocess, sys

probe, folder, truth = sys.argv[1:4]
verbose = len(sys.argv) > 4
notes = collections.defaultdict(list)
for line in open(truth):
    n, a, b, m = line.split("\t")
    notes[n].append((float(a), float(b), float(m)))
files = sorted(f for f in glob.glob(folder + "/*.wav") if os.path.basename(f)[:-4] in notes)
with concurrent.futures.ThreadPoolExecutor(6) as ex:
    outs = list(ex.map(lambda f: subprocess.run([probe, "slices", f], capture_output=True, text=True, check=True).stdout, files))
halves = [collections.Counter(), collections.Counter()]
for i, (f, out) in enumerate(zip(files, outs)):
    name, c, role = os.path.basename(f)[:-4], collections.Counter(), "-"
    for line in out.splitlines():
        _, role, a, b, hz = line.split("\t")
        a, b, hz = float(a), float(b), float(hz)
        on = [m for s, e, m in notes[name] if min(b, e) - max(a, s) > 0.04]
        if not on:
            c["rest"] += 1
            c["rest tuned"] += hz > 0
        elif hz <= 0:
            c["untuned"] += 1
        else:
            h = 69 + 12 * math.log2(hz / 440)
            c["right" if any(abs((h - m + 6) % 12 - 6) < 0.6 for m in on) else "wrong"] += 1
    halves[i % 2] += c
    # Every file counts the same, however many slices it has.
    n = max(1, c["right"] + c["wrong"] + c["untuned"])
    for k in ("right", "wrong", "untuned"):
        halves[i % 2]["share " + k] += c[k] / n
    halves[i % 2]["files"] += 1
    halves[i % 2]["files that tune"] += role in ("bass", "drone", "pitched-hit", "tone")
    if verbose:
        print(f"{name:20} {role:11} right {c['right']:3} wrong {c['wrong']:3} untuned {c['untuned']:3}")
for n, h in zip("AB", halves):
    shares = ", ".join(f"{k} {100 * h['share ' + k] / h['files']:.0f}%" for k in ("right", "wrong", "untuned"))
    print(f"half {n}: {h['files that tune']} of {h['files']} files tune; slices: {shares}; {h['rest tuned']} of {h['rest']} rests given a note")
