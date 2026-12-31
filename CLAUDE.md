# Marrow

Chance-driven sample chopper, Raag/microtonal phrase generator, and spectral chimera instrument.
One Blood 0.0.25 engine (`libmarrow_engine.a`) wrapped as CLAP, VST3, and Standalone Mac `.app`.

## ARCHITECTURE
- `BRIEF.md` — full v1/v2 product, DSP, and visual specification.
- `spikes/ui/marrow-ui-ref.html` — locked interactive UI reference (Hybrid A×B, Porcelain + Blush / Light Bone / Dark Marrow, Hollow Slit knobs, notched specimen tabs).
- `docs/ARCHITECTURE.md`, `docs/DSP_RESEARCH.md` — the build plan and the maths. Measured corrections are in DSP_RESEARCH sections 5.1 to 5.3, and those win.
- `spikes/dsp/` — the three numerical spikes: a Blood test package plus `native/swap_stress.c`. Reference for M1 and M2, not shipped.
- `engine/` — Blood 0.0.25 package `marrow`. Built so far (M1 to M3): `fft.blood` (planned FFT), `scales.blood` (major, minor, 17 raags, `.scl` reader, snapping), `analysis.blood` (hits, pitch, brightness, slicing), `pool.blood` (roles, loaded samples, cache file). `sequencer.blood` (recipes, phrases, tihai, undo, keeps), `step_fx.blood` (jawari buzz, tuned comb), `engine.blood` (the audio thread: timing, voices, mix), `chimera.blood` (three ways to blend two sounds, and the shared FFT plans in `Studio`), `ghost.blood` (the blurred bed), `export.blood` (WAV, stems, MIDI). `probe.blood` prints what the analysis hears in WAV files and `demo.blood` renders phrases to WAV; neither is part of the plugin. Still to come: the C interface.
- A sample's path: decoded 48 kHz stereo → `Pool.add` → `Cache.get`, or `Analyzer.analyze` → `role_of` → `Pool.cast` hands the sequencer a family to pick from.
- A phrase's path: `Session` edits a small `Recipe` (samples and seeds) → `build` turns it into a `Phrase` with its own copy of every sound → `Studio.dress` adds the chimera and ghost → `Session.bank` → `Engine.render`. After a swap call `Engine.adopt` and pass the old bank too until `fading` is false.
- `ui/` — (planned) shared `WKWebView` HTML/Canvas UI used by CLAP, VST3, and Standalone.
- `shell/clap/` — (planned) thin C/ObjC CLAP wrapper + `ExtAudioFile` decoder + `NSDraggingSession`.
- `shell/standalone/` — (planned) thin macOS CoreAudio + `WKWebView` host `.app`.

## CONSTRAINTS
- Blood pinned to `0.0.25` in `package.blood` (latest verified stable on this Mac).
- Zero allocations, locks, or file I/O on the real-time audio callback thread (`blood_thread_enter` installed before audio start; all decoding, analysis, and offline Spectral Chimera / Ghost STFTs run on background worker threads).
- Least access: omit `.Net` from Blood `caps` — Marrow stays 100% offline/local.
- Sign Mac dev builds with the Developer ID certificate in the keychain (never ad hoc).
- Follow the locked visual grammar in `spikes/ui/marrow-ui-ref.html`: no generic hardware chrome, no TE knobs, no bordered cards, Bayer dither strictly for spectral/chimera/ghost elements.
- `filos` integration is explicitly out of scope.

## DECISIONS
- 2026-12-29 · Gemini 4 Neon · Project initialized (`maahirbr/marrow`, private). Locked name **Marrow**, architecture (shared Blood 0.0.25 `staticlib` → CLAP + VST3 via `clap-vst3` + Standalone Mac `.app`), v1/v2 scope including offline Spectral Chimera + Ghost bed, and locked UI reference (Hybrid A×B, Porcelain + Blush default + Light Bone / Dark Marrow toggle, bolder Grotesque + Mono, notched specimen controls, Hollow Slit knobs).
- 2026-12-31 · claude-opus-5-6 · Spikes run before M1. Use our own planned FFT (about 2x faster than `pkg/audio`), reject YIN readings at the bottom of the window's range, solve the comb delay with the DC blocker included (the doc's formula was up to 202 cents sharp), and budget memory for 4 live phrases, not 3.
- 2026-12-31 · claude-opus-5-6 · M1. Analysis runs at 48 kHz only and the decoder converts, so every threshold has one meaning. Raags store only the notes they sing. The cache is keyed by path, time and size and carries a hash, so damage or a version change means a fresh analysis, never wrong data. Raise `ANALYSIS_VERSION` whenever the analysis changes its answers.
- 2026-12-31 · claude-opus-5-6 · M2. The knobs act on a finished phrase: each hit carries the density and break settings where it appears or drops out, and its pitch at five Pitch settings, so turning a knob never rebuilds. Undo and keeps store recipes, not audio, and the same recipe always rebuilds the same phrase. The engine cuts its blocks where a hit begins, so any host block size gives the same sound. Every layer breaks at the same place, or Break never reaches silence. The Fable review led to: a cap on how far a quiet slice is boosted, Drift fixed per step so a hit never moves once it is near, and one test per knob and effect, each checked by breaking the code on purpose. Open for M4: a bank rebuild copies each keep's sound again.
- 2026-12-31 · claude-opus-5-6 · M3. The chimera is a 25th layer with its own hits, so the Morph knob works on a finished phrase like Density does. The ghost is a fixed 5.5 s loop with no beat, so a tempo change never rebuilds it. Exports use the same engine and the same rules for which hits play (`plays`, `turnaround`), after a run-up, so a file loops cleanly and matches what was heard. A stem runs everything and mutes the rest, so ducking matches the whole; the parts add up exactly until something passes 0.7, where the output's soft ceiling bends each file on its own. A bass that plays notes goes in the tonal stem. Finished keeps are stored, so changing the live phrase doesn't rebuild them. MIDI bends each note into the raag and expects the DAW's usual two-semitone bend range.

## VERIFY
- Use `~/.blood/toolchains/v0.0.25/blood`; a bare `blood` is not on PATH.
- `cd spikes/dsp && blood test`: passed=18 failed=0. `blood run --release` prints the measurements.
- `spikes/dsp/native/run.sh`: PASS three times. The last run is broken on purpose and must be caught.
- `cd engine && blood test`: passed=107 failed=0. `blood check`: ok. `blood lint` warns two `conditional_assert` in the tests, `unwired_export` until M4 connects the C interface, and advises on large copied structs.
- `blood build --release -o build/probe && python3 tools/score_apple.py build/probe` (in `engine/`, about 30 s): about 313 notes right, 5 wrong. A big drop means the analysis got worse.
- `blood build marrow.demo.main --release -o build/demo && build/demo OUT_FOLDER SEED SCALE ROOT *.wav` (48 kHz stereo files): eight WAVs, every line `finite true`, well under 1% of one core, then `export.wav`, three stems and `export.mid`.
- CLAP/VST3/Standalone build scripts and offline render checks to be added as v1 lands.

@MISTAKES.md
