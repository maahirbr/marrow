# How Marrow stays in tune (1 January 2027)

Maahir's first test in a DAW: "it does NOT sound in tune at all". Measured on their HyperSound pack (918 files), for three reasons:

1. Keys written in file names were ignored, and 35% to 74% of the slices of melodic loops were played as they were, in their own key.
2. Each layer walked the scale on its own, so the layers rarely agreed on a chord.
3. The scales were just intonation, up to 20 cents away from samples and DAWs, which are in equal temperament.

## What happens now
- `read_name` takes a key (`Dmin`), a note (`G#`) or a drum word out of the file's name. Without one, `Analyzer.home` listens to loops: the notes that hold still, compared with the 24 keys.
- `Analyzer.tune` decides for each slice. One clear note is moved to a note of the scale. A chord or a melody is moved whole, by the semitones from its key to the phrase's. A drum is never moved.
- Pitch below 38% keeps every sound on the root, third and fifth. The bass leaves out the third. Above that they walk the scale.
- Where a sample has several slices, the ones that agree best with the chord are used. The comb rings on the root or fifth, and a tape stop never lands on a note.

## Measured
Share of the tonal stem's partials on the key's notes, 16 phrases from the pack, old engine against new:

| | on the scale | worst phrase | on the chord | worst phrase |
|---|---|---|---|---|
| No tuning at all | 0.42 | 0.27 | 0.18 | 0.11 |
| Before | 0.48 | 0.28 | 0.23 | 0.09 |
| Now | 0.50 | 0.41 | 0.33 | 0.19 |

The pack's own loops, cut up and not moved, reach 0.49 on their own key, so 0.50 is as far as this measure goes.

Key by ear, on loops whose name gives the key: about half are heard with the right notes or one note off, about one in six wrong, the rest not at all. So a key in the file's name is worth having.

## Morph
The blend was 15 dB below everything else with the knob at the top. It is level with it now: 16 dB below at 40%, 7 at 70%, 0 at 100% (medians of 12 phrases).
