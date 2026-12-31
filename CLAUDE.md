# Marrow

Chance-driven sample chopper, Raag/microtonal phrase generator, and spectral chimera instrument.
One Blood 0.0.25 engine (`libmarrow_engine.a`) wrapped as CLAP, VST3, and Standalone Mac `.app`.

## ARCHITECTURE
- `BRIEF.md` — full v1/v2 product, DSP, and visual specification.
- `spikes/ui/marrow-ui-ref.html` — locked interactive UI reference (Hybrid A×B, Porcelain + Blush / Light Bone / Dark Marrow, Hollow Slit knobs, notched specimen tabs).
- `engine/` — (planned) Blood 0.0.25 staticlib (`libmarrow_engine.a`): folder scan + descriptor cache, slicing, key/Raag tuning, sequencer, offline Spectral Chimera & Ghost bed, step-FX, WAV/MIDI export.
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

## VERIFY
- `blood test` passes with 0 failures (once `engine/` is created).
- CLAP/VST3/Standalone build scripts and offline render checks to be added as v1 lands.

@MISTAKES.md
