#!/usr/bin/env python3
"""How phrases compare with real drummers, bar by bar: `score_phrases.py MEASURE KIT_FOLDER GROOVE_MIDI_FOLDER [COUNT]`.

MEASURE is `blood build marrow.measure.main --release -o build/measure`. KIT_FOLDER has 48 kHz stereo WAVs named after what they
are. GROOVE_MIDI_FOLDER is the unpacked MIDI-only Groove MIDI Dataset by Magenta (CC BY 4.0), for this test only, never shipped."""
import collections, csv, glob, os, random, statistics as st, subprocess, sys
from concurrent.futures import ProcessPoolExecutor

GROOVES = ['free', 'four on the floor', 'half-time', 'breakbeat', '2-step', 'dembow', 'triplets', 'cumbia', 'random']
WEIGHT = [0 if s == 0 else -1 if s == 8 else -2 if s % 4 == 0 else -3 if s % 2 == 0 else -4 for s in range(16)]


def syncopation(steps):
    """Longuet-Higgins and Lee: every note that is followed by a rest on a stronger step counts by how much stronger."""
    steps = sorted(steps)
    total = 0
    for i, s in enumerate(steps):
        rest = (steps[(i + 1) % len(steps)] - s - 1) % 16 if len(steps) > 1 else 15
        strongest = max((WEIGHT[(s + k) % 16] for k in range(1, rest + 1)), default=-9)
        total += max(0, strongest - WEIGHT[s])
    return total


def kind(name):
    n = name.lower()
    return 'K' if 'kick' in n else 'H' if 'hat' in n else 'S' if 'snare' in n or 'clap' in n else 'O'


def drummers(root):
    """Bars as lists of (kind, step)."""
    notes = {36: 'K', 35: 'K', 38: 'S', 40: 'S', 37: 'S', 42: 'H', 22: 'H', 44: 'H', 46: 'H', 26: 'H', 51: 'H', 53: 'H', 59: 'H'}
    bars = []
    for row in csv.DictReader(open(os.path.join(root, 'info.csv'))):
        if row['beat_type'] != 'beat' or row['time_signature'] != '4-4':
            continue
        b = open(os.path.join(root, row['midi_filename']), 'rb').read()
        division, hits, at = int.from_bytes(b[12:14], 'big'), collections.defaultdict(list), 14
        while at < len(b):
            size = int.from_bytes(b[at + 4:at + 8], 'big')
            p, end, now, status = at + 8, at + 8 + size, 0, 0

            def number(p):
                v = 0
                while True:
                    v = v << 7 | b[p] & 127
                    p += 1
                    if not b[p - 1] & 128:
                        return v, p
            while p < end:
                wait, p = number(p)
                now += wait
                if b[p] & 128:
                    status, p = b[p], p + 1
                if status == 0xff:
                    n, p = number(p + 1)
                    p += n
                elif status in (0xf0, 0xf7):
                    n, p = number(p)
                    p += n
                else:
                    if status >> 4 == 9 and b[p + 1]:
                        step = round(now * 4 / division)
                        hits[step // 16].append((notes.get(b[p], 'O'), step % 16))
                    p += 1 if status >> 4 in (12, 13) else 2
            at = end
        # The first and the last bar are often cut, and a bar without a kick is a break.
        whole = [hits[k] for k in sorted(hits)[1:-1] if any(h[0] == 'K' for h in hits[k])]
        bars.append(whole)
    return [b for f in bars for b in f], [random.Random(7).choice(f) for f in bars if f]


def phrases(tool, files, groove, count):
    out = subprocess.run([tool, 'phrases', str(groove), str(count)] + files, capture_output=True, text=True, check=True).stdout
    for line in out.splitlines():
        names, hits = line.split('\t')
        kinds = [kind(n) for n in names.split(',')]
        yield [(kinds[int(a)], int(b), float(c), float(d)) for a, b, c, d in (h.split() for h in hits.split(';') if h)]


def score(bars, apart):
    """`apart` are bars that have nothing to do with each other, for the likeness."""
    def of(bar, k): return {s for q, s in bar if q == k}
    rows = collections.defaultdict(list)
    for bar in bars:
        for k in 'KSH':
            rows[k].append(len(of(bar, k)))
        rows['double'].append(sum(c - 1 for (k, _), c in collections.Counter(bar).items() if k in 'KSH'))
        rows['silent'].append(16 - len({s for _, s in bar}))
        rows['sync K'].append(syncopation(of(bar, 'K')))
        rows['sync all'].append(syncopation({s for _, s in bar}))
    def vector(bar): return [float((k, s) in set(bar)) for k in 'KSH' for s in range(16)]
    vs = [vector(b) for b in apart[:600]]
    like = [st.correlation(a, b) for a, b in zip(vs, vs[1:]) if len(set(a)) > 1 and len(set(b)) > 1]
    rows['likeness'] = like or [0]
    return rows


def show(name, rows):
    cells = []
    for k in ('K', 'S', 'H', 'double', 'silent', 'sync K', 'sync all', 'likeness'):
        q = sorted(rows[k])
        cells.append(f"{st.mean(q):5.2f} ({q[len(q) // 10]:.3g}-{q[len(q) * 9 // 10]:.3g})")
    print(f'{name:24}' + ' '.join(f'{c:>17}' for c in cells), flush=True)


def main():
    tool, kit, root = sys.argv[1:4]
    count = int(sys.argv[4]) if len(sys.argv) > 4 else 1000
    print(f"{'mean (10th-90th)':24}" + ' '.join(f'{c:>17}' for c in ('kicks', 'snares', 'hats', 'doubled', 'silent steps', 'sync kick', 'sync all', 'likeness')))
    bars, apart = drummers(root)
    show(f'{len(bars)} drummers\' bars', score(bars, apart))
    files = sorted(glob.glob(os.path.join(kit, '*.wav')))
    with ProcessPoolExecutor(4) as pool:
        for rows in pool.map(judge, [(tool, files, g, count) for g in range(len(GROOVES))]):
            for name, r in rows:
                show(name, r)


def judge(job):
    tool, files, g, count = job
    made, rows = list(phrases(tool, files, g, count)), []
    for density in (0.3, 0.6, 0.9):
        dice = random.Random(1)
        heard = [[(k, s) for k, s, d, c in p if d <= density and dice.random() < c] for p in made]
        rows.append((f'{GROOVES[g]} {density:.0%}', score(heard, heard)))
    return rows


if __name__ == '__main__':
    main()
