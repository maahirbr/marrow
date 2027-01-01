#!/bin/bash
# Both scores at once: blood-sound's answer key and Apple's samples.
cd "$(dirname "$0")/.."
B=~/Code/blood-sound/out
T=$(mktemp -d)
python3 tools/score_notes.py build/probe $B/all $B/truth.tsv $1 > "$T/a" & python3 tools/score_apple.py build/probe > "$T/b" & wait
cat "$T/a" "$T/b"
