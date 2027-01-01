# Marrow — Build Brief

> The brief from before the build. The raags and their terms were taken out on 1 January 2027 at Maahir's word: see `docs/TUNING.md` and CLAUDE.md, DECISIONS.

Chance-driven multi-layer sample chopper, Raag/microtonal phrase generator, and spectral chimera instrument. Built with one shared **Blood 0.0.25** static library core (`libmarrow_engine.a`) powering three deliverables: **CLAP**, **VST3** (via `~/Code/clap-vst3` / `clap-wrapper`), and a **Standalone Mac `.app`** sharing one `WKWebView` UI.

---

## 1. Product thesis
Inspired by the effortless "choose a folder, press one button, listen, hold, keep, drag WAV" loop of `phrz` (nokbeats), pushed deeper for experimental electronic and Hindustani-influenced production (Burial, OPN, Amon Tobin, Arca, SOPHIE, Lorn, Noisia/Chee/Eprom/Mr. Bill, plus Hindustani raag/taal). No generative AI, no bloated 200-knob cockpit: deeper musical intelligence lives *underneath* a calm, immediate surface.

---

## 2. Architecture (one core, three targets)
- **`engine/` (Blood 0.0.25 → `libmarrow_engine.a` via `blood build --emit staticlib --emit-header`):**
  - Folder scanner + local descriptor cache (spectral centroid, transient sharpness, pitch confidence).
  - Slicer (onset/transient, equal divisions, random segments, or auto per layer).
  - Key / pitch-class detector + varispeed pitch engine (no time-stretch; pitched up = shorter, pitched down = longer) supporting 12-TET major/minor, 17 built-in Raag `.scl` scales (from `~/Code/sound-design/scales/`), and custom dropped `.scl` files with optional Sa/Pa gravity.
  - 24-layer grid sequencer (density, scatter/even/bunch grouping, phrase breaks, per-pass hit probability, groove drift, and Tihai 3× cadence endings landing on beat 1 / Sam).
  - Offline **Spectral Chimera** generator (runs on background worker thread, ~10–30 ms, writes stereo float buffer into RAM layer → **0 ms real-time FFT latency**):
    1. **Cross-Synthesis:** transient/envelope contour of Layer A imprinting the harmonic spectrum of Layer B.
    2. **Mid-Slice Morph (A → B):** magnitude + phase-locked spectral interpolation across a slice.
    3. **Spectral Intersect (`|A| × |B|`):** keeps only shared harmonics between two layers.
  - Offline **Ghost** spectral bed generator: averages the harmonic spectrum of active tonal layers, blurs phases (PaulStretch-style), tuned to the phrase's key/Raag.
  - Per-step **Step-FX** lane (`r` reverse, `s` stutter/retrig ramp, `f` spectral freeze/smear, `c` metallic comb/formant ping, `d` delay, `b` tape stop / jawari buzz) + cross-layer duck/choke.
  - Undo/Redo history, Hold per layer, Keep 1–4 slots (bar- or phrase-quantized switching), offline WAV + Stem (Drums/Tonal/Texture) + MIDI export.
- **`ui/` (shared HTML/Canvas/JS):** One UI shared by CLAP, VST3, and Standalone `.app` inside `WKWebView`.
- **`shell/clap/` (C/ObjC):** Thin CLAP host (`clap_entry`), `ExtAudioFile` background audio decoder (WAV, AIFF, MP3, M4A, FLAC, OGG), `NSDraggingSession` for drag-out WAV/Stems/MIDI, DAW tempo/transport sync, MIDI note triggers for Keep 1–4 / New Phrase, DAW parameter automation.
- **`shell/vst3/`:** Wrapped from `Marrow.clap` via `~/Code/clap-vst3` (`clap-wrapper`).
- **`shell/standalone/` (ObjC):** Thin macOS `.app` (~200 lines) hosting the exact same `WKWebView` UI + CoreAudio callback (`blood_thread_enter` on audio thread start, lock-free state swap — see `~/Code/achudio-mini`).

---

## 3. Locked UI direction
Interactive reference saved at [spikes/ui/marrow-ui-ref.html](spikes/ui/marrow-ui-ref.html).

- **Lineage & discipline:** Adapts the calm, surgical, zero-box typographic clarity of `~/Code/spoor` (no Teenage Engineering knobs, no hardware chrome, no bordered cards or generic pills).
- **Layout (Hybrid A × B):**
  - **Left:** Loaded samples list (click to Hold, red dot = held, pink = chimera) + compact 16-step unit-square strips.
  - **Center:** Hairline causal threads converging through one focal crimson node from firing/held layers into the active slivers on the right.
  - **Right:** Open **Pitch × Time Raag Loom** (time left → right, Raag/scale swaras bottom → top, Sa hairline, unpitched percussion strip underneath, clickable `tihai 3× → sam` bracket under the final 4 steps).
  - **Bottom:** 5 **Hollow Slit** cross-section knobs (`Density`, `Break`, `Size`, `Pitch`, `Morph`) + live chimera readout + notched `New phrase` (primary, crimson left spine) and `New sounds` (secondary, pink left spine) action stamps.
- **Palettes (shipped as a toggle, Porcelain + Blush default):**
  - **Porcelain + Blush (default):** `#faf6f3` bg, `#181113` ink, `#4e4246` mid, `#82757a` ash, `#e7dce0` dim, `#d96b8c` marrow pink, `#f4d6df` blush soft, `#d11d30` deep marrow red.
  - **Light Bone:** `#f2ece2` bg, `#171313` ink, `#cf6c85` pink, `#c42029` red.
  - **Dark Marrow:** `#050404` bg, `#f5f0e8` bone white, `#f2b6c4` pale pink, `#e3343b` red.
- **Typography:** Bolder **Grotesque** (`Helvetica Neue` / system grotesque, 500–700 weights) for title, sample names, swaras, and action stamps; **tabular Mono** (`SF Mono` / `Geist Mono`, 500–600 weights) for BPM, percentages, and step-FX codes.
- **Signature controls:**
  - **Notched bone-cut specimen tabs** (4px top-right chamfer + micro state square) for `samples`, `steps`/`fx`, `pitch × time`, `ghost bed`, `tihai`, `KEEP 1–4`, `drag wav · stems · midi`.
  - **Hollow Slit knobs:** 17 outer radial ticks + scaling Bayer-dithered marrow core + open center bone canal + negative-space channel carved through the dither with a crimson hairline pointer and square tip pip.
  - **Bayer 4×4 dither:** used *strictly* for spectral/synthesized elements (Chimera slivers, Ghost bed, knob core), never as generic decoration.

---

## 4. v1 vs v2 scope
- **v1 (build after Opus 5.6 reset on 31 Dec 11:30 IST):**
  - Blood 0.0.25 `staticlib` engine + `blood test` offline verification suite.
  - CLAP + VST3 (`clap-vst3`) + Standalone Mac `.app`.
  - Recursive folder pool + smart role casting (low / percussive / tonal / texture + mood casts).
  - Slicing + key detection + 12-TET & Raag/`.scl` tuning with Sa/Pa gravity.
  - Offline Spectral Chimera layers (Cross-Synth, A→B Morph, Intersect) + Ghost spectral bed.
  - 5 Hollow Slit knobs + Hold + Keep 1–4 + Undo.
  - Step-FX (`r`, `s`, `f`, `c`, `d`, `b`) + cross-layer duck/choke.
  - Groove drift + Tihai turnaround.
  - Drag WAV, Drag Stems (by role), Drag MIDI.
- **v2:**
  - Live real-time Spectral Morph step-FX / macro (pre-allocated 1024-pt STFT, zero audio-thread allocs).
  - Live Input & Self-Resample layer ("Eat the Track").
  - Osmose / MPE live macro bending (pressure + CC74).
  - Groove-steal from dropped drum loop.
  - 24-bus stereo multi-out.

---

## 5. Local reference repos on this Mac
- `~/Code/achudio-mini` — Blood audio engine, `blood_thread_enter` real-time callback safety, CoreAudio bridge.
- `~/Code/bandbank-clap` & `~/Code/clap-vst3` — CLAP plugin structure, `WKWebView` editor, `clap-wrapper` VST3 build.
- `~/Code/sound-design/scales/` — 17 Raag `.scl` files + `site/data/shruti.js`.
- `~/Code/spoor` — visual restraint, Bayer dither (`spikes/month/look.js`), causal thread grammar.
