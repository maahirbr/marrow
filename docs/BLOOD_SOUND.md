# What Marrow takes from blood-sound

[blood-sound](https://github.com/anomalyco/blood-sound) (MIT, Kit Langton) renders instruments, drums and foley from
code. Read on 1 January 2027 at commit `82a87dbebcad3ed19f0a5cd9f4adbe85ccf9c86e`. It needs Blood 0.0.29, which is
installed beside ours in `~/.blood/toolchains/v0.0.29`. Marrow stays on 0.0.25 and contains none of its code.

## Taken: an answer key

It knows which notes it played, so its 90 instrument phrases test what Marrow hears. They showed that most melodic
loops were heard as drums and never tuned. Share of the slices a phrase could play:

| | tuned to a real note | tuned to a wrong one | not tuned |
|---|---|---|---|
| before | 20% | 0.5% | 80% |
| after | 72% | 8% | 20% |

The thresholds were chosen while looking at both halves of the files, so treat this as a fitted score. Apple's
samples are the outside check. Loops heard as holding notes: guitar 11 to 30 of 34, piano 0 to 5 of 5, synth 8 to 19
of 28. Kicks, snares and breaks didn't change. Of 300 single drums, 49 would now be tuned, up from 20: mostly cowbells,
congas, woodblocks and toms, and wrongly a few others such as a rim. Drum loops went from 3 to 5 of 49. "Right"
means any note sounding in the slice, in any octave; a random guess gets 26%.

Still wrong or missed: struck bars and tubular bells, whose partials fit no single note; about a third of the slices where nothing plays (a tail still rings there); a wobbling low note (reese,
timpani), which the hit finder cuts to scraps; very short strokes (marimba). A stricter hit finder was tried and lost
more real hits than it saved.

## To run it again

```sh
git clone https://github.com/anomalyco/blood-sound ~/Code/blood-sound && cd ~/Code/blood-sound
git checkout 82a87dbebcad3ed19f0a5cd9f4adbe85ccf9c86e
cp MARROW/engine/tools/marrow_truth.blood.txt examples/scores/marrow_truth.blood
export PATH=~/.blood/toolchains/v0.0.29:$PATH BLOOD_SOUND_ROOT=$PWD
./scripts/sounds instruments >/dev/null && mkdir -p out/all
blood build sounds_examples.marrow_truth.main -o out/truth
ids=$(target/lab instruments | sed '/^Drum kits/,$d' | cut -f1 | grep '^  ' | tr -d ' ')
echo $ids | tr ' ' '\n' | xargs -P 6 -I{} target/lab compose {} --dry --out out/all/{}.wav   # about 5 minutes
out/truth $(echo $ids) > out/truth.tsv
```

Then, in `engine/`: `blood build --release -o build/probe && tools/check_notes.sh`.

## Not taken, worth a look

- `phys/sympathetic.blood`, strings that ring along with the notes. Tuned to the raag it would be a tarab, the
  sympathetic strings of a sitar or sarangi. It is built for 88 piano keys, so we would write our own.
- `fx/soft_clipper.blood`, a cleaner output ceiling. It adds 19 samples of delay.
