# Marrow — Technical Architecture & FFI Plan

This document specifies the exact C ABI boundary, real-time safety model, background worker pipeline, Blood 0.0.25 `pkg/audio` reuse, shell architecture (CLAP, VST3, Standalone), and v1 build milestones for **Marrow**.

It was the plan for the v1 build. Where the build went another way, "As built" below wins.

## As built (1 January 2027)

- **Files.** `shell/shared/marrow_core.{h,m}` is one instance without a window or a host: worker thread, phrase swap, knobs, saving. `marrow_window.{h,m}` is the window. `shell/standalone/main.m` and `shell/clap/marrow_clap.m` only translate. There is no `marrow_worker.m`, `marrow_gui_mac.m` or `ghost.blood` split as section 1 had it, and tests sit in `engine/src/*_tests.blood` and `shell/test/`.
- **C interface.** `engine/src/ffi.blood` is the truth, and `build/marrow_engine.h` is generated from it. Handles are plain numbers. Section 4 is only the first sketch.
- **Knobs** are one atomic number each, not a 3-slot exchange: none of them has to change together with another.
- **The worker** is one thread with a queue, not a GCD queue, because the Blood runtime wants to be entered once per thread. A folder is read in slices of about 20 ms between other jobs, so buttons answer during a scan. Ten presses in a row build one phrase, the last.
- **Memory.** The analysis is kept, the sound is not: a sample is decoded again when a phrase picks it. A phrase is 10 to 16 MB and takes 0.2 to 0.4 s to build.
- **Threads.** There is no process-wide thread hook, which a plugin must not install in a DAW. The first call on a new audio thread may allocate once, so the plugin makes that call in `start_processing`.
- **Exports** are made in the temporary folder. When a drag starts they are copied to `~/Music/Marrow`, because a DAW may play a dropped file from where it lies, and removed again if they were dropped nowhere.
- **Scales and words.** The raags and their terms below were taken out after the first listening test. `engine/src/scales.blood` has the list, and `docs/TUNING.md` says how sounds are kept in key. What this plan calls tihai is the fill.
- **The VST3** builds from `shell/vst3/CMakeLists.txt` with the sources in `~/.cache/clap-vst3`, without a network.

---

## 1. Repository Layout

```text
marrow/
  BRIEF.md                      # Locked product, DSP, and visual specification
  CLAUDE.md                     # Repo rules, constraints, decisions, verify commands
  docs/
    ARCHITECTURE.md             # This document
    DSP_RESEARCH.md             # Concrete DSP math, defaults, edge-case traps & 31 Dec spikes
  spikes/ui/
    marrow-ui-ref.html          # Locked interactive UI reference (Hybrid A×B)
  engine/                       # Blood 0.0.25 staticlib -> build/libmarrow_engine.a
    package.blood               # toolchain: "0.0.25", deps: [audio (caps: [.Fs])], no .Net
    src/
      ffi.blood                 # @export("marrow_*") C ABI entry points + @repr(C) types
      engine.blood              # Top-level Engine, atomic snapshot swap, RT render loop
      pool.blood                # Sample pool, role casting (low/perc/tone/tex), descriptor cache
      analysis.blood            # Centroid, transient sharpness, onset slicing, YinDetector pitch
      scales.blood              # 12-TET + 17 built-in Raags (shruti ratios + active swaras) + .scl parser
      sequencer.blood           # 24-layer grid, density/scatter/breaks, groove drift, Tihai 3x -> Sam
      chimera.blood             # Offline STFT: Cross-Synthesis, Mid-Slice Morph (A->B), Intersect
      ghost.blood               # Offline PaulStretch-style blurred harmonic Ghost bed
      step_fx.blood             # Real-time step-FX (r, s, f, c, d, b) + cross-layer duck/choke
      export.blood              # Offline bounce to WAV, Stems (Drums/Tonal/Texture), and MIDI (SMF)
    tests/                      # Offline deterministic `blood test` suite
  ui/
    index.html                  # Production WKWebView UI (evolved from spikes/ui/marrow-ui-ref.html)
  shell/
    shared/
      marrow_decoder.m          # ExtAudioFile background decoder (WAV/AIFF/MP3/M4A/FLAC/OGG -> f32 stereo)
      marrow_worker.m           # Serial GCD background queue for scan, decode, analysis, chimera, ghost, export
      marrow_gui_mac.m          # WKWebView host (MRRW01*), 30 Hz poll, folder drop, NSDraggingSession drag-out
      marrow_gui.h              # C callback interface shared by CLAP and Standalone
    clap/
      marrow_clap.c             # Thin CLAP plugin (params, state, gui, notes, transport, audio process)
      Info.plist
    standalone/
      marrow_standalone.m       # ~200-line CoreAudio AudioOutputUnit + NSWindow + WKWebView host
      Info.plist
  build.sh                      # Builds libmarrow_engine.a, Marrow.clap, Marrow.vst3, Marrow.app (Developer ID signed)
```

---

## 2. Blood 0.0.25 Staticlib Build & Runtime Rules

### Build Command
```sh
~/.blood/toolchains/v0.0.25/blood build engine/src/ffi.blood \
  --release \
  --emit staticlib \
  --emit-header build/marrow_engine.h \
  --rt-prefix marrow_rt \
  -o build/libmarrow_engine.a
```

- **Why `--rt-prefix marrow_rt` is mandatory:** Blood's `staticlib` embeds its runtime. A non-`blood` prefix hides runtime internals and renames `blood_thread_enter`, `blood_thread_leave`, and `blood_last_trap_code` to `marrow_rt_*`. If a DAW loads Marrow alongside another Blood-powered plugin, their runtimes cannot collide.
- **`package.blood` constraints:**
  - `toolchain: "0.0.25"`
  - `caps: [.Fs]` only (for local descriptor cache + temp export files). **Omit `.Net`** so Marrow is 100% offline/local.
- **Trap handling:** Native `staticlib` `@export` functions return `0` / `NULL` on trap. Non-RT C callers check `marrow_rt_last_trap_code()` immediately on the same thread (`0` = success).
- **Zero-allocation RT enforcement:** Every function reachable from `marrow_process` is annotated with `@budget(max_heap_allocs: 0)` (verified at compile time by Blood, matching `~/Code/achudio-mini/app/engine.blood`).

### Real-Time Thread Safety (`marrow_rt_thread_enter`)
Following `~/Code/achudio-mini/native/bridge.m`:
1. Blood uses per-thread variables that macOS allocates lazily on first touch. CoreAudio and DAW hosts spawn fresh audio threads on device start.
2. Both `shell/standalone/marrow_standalone.m` and `shell/clap/marrow_clap.c` install a `pthread_introspection_hook_install` hook once at init (chaining any prior hook) that touches TLS and calls `marrow_rt_thread_enter()` on `PTHREAD_INTROSPECTION_THREAD_START` (and `marrow_rt_thread_leave()` on `PTHREAD_INTROSPECTION_THREAD_TERMINATE`).
3. On the audio callback thread itself: **zero heap allocations, zero mutexes/locks, zero ObjC message sends, zero file I/O, zero JSON formatting.**

---

## 3. Reusing Blood 0.0.25 `pkg/audio`

Blood 0.0.25's first-party `audio` package (`~/.blood/toolchains/v0.0.25/share/skill/pkg.sig`) already ships tested DSP building blocks. Use them directly instead of re-implementing:

| Marrow Need | Blood 0.0.25 `pkg/audio` Primitive |
|---|---|
| Offline STFT (Spectral Chimera & Ghost bed) | `audio.fft_radix2_inplace`, `audio.ifft_radix2_inplace`, `audio.hann_window` (`PV_FFT_N = 2048`, `PV_HOP = 512`) |
| Key / pitch-class detection + pitch confidence | `audio.YinDetector` (`PitchReading { hz, clarity }`) |
| Transient / onset detection | `audio.Buffer.onset_frame`, `audio.measure_transient_offset_s` |
| Varispeed playback & comb/delay interpolation | `audio.hermite4`, `audio.hermite_tap` |
| Step-FX filters & jawari/buzz saturation | `audio.CytomicSvf`, `audio.tanh7`, `audio.denorm_guard` |
| Cross-layer duck/choke | `audio.SidechainDucker` |
| Stereo panning & output safety | `audio.equal_power_pan`, `audio.LimiterSmooth`, `audio.apply_true_peak_limiter` |
| Beat grid & groove timing | `audio.BeatGrid`, `audio.Groove` |
| Drag-out WAV & Stems encoding | `audio.encode_wav_i24`, `audio.encode_wav_f32`, `audio.write_wav` |

**Not in `pkg/audio` (write cleanly in `engine/src/`):**
- Multi-format audio decoding (MP3, M4A, FLAC, OGG, AIFF) → handled in `shell/shared/marrow_decoder.m` via Apple `ExtAudioFile` (zero external decoder deps).
- Standard MIDI File (SMF) export → small ~100-line writer in `engine/src/export.blood`.
- Scala `.scl` parser + 17 Raag tables → `engine/src/scales.blood` (seeded from `~/Code/sound-design/scales/*.scl` and active-swara masks `u:true` from `~/Code/sound-design/site/data/shruti.js`).

---

## 4. C ABI / FFI Contract (`libmarrow_engine.a` ↔ Shells)

All C-facing structs are `@repr(C)` and verified at startup via `marrow_abi_sizes()` (asserting `sizeof` matches C, as in `achudio-mini`).

### 4.1 Core Types

```c
// Opaque engine handle owned by the CLAP instance or Standalone app.
typedef struct MarrowEngine MarrowEngine;

// Real-time macro parameters (published via lock-free 3-slot exchange).
// Matches DAW automatable parameters + bottom-deck Hollow Slit knobs.
typedef struct {
    float density;        // 0..1  (Hollow Slit knob 1)
    float brk;            // 0..1  (Hollow Slit knob 2: phrase break / silence)
    float size;           // 0..1  (Hollow Slit knob 3: slice length)
    float pitch_spread;   // 0..1  (Hollow Slit knob 4: Raag/scale pitch range)
    float morph;          // 0..1  (Hollow Slit knob 5: Chimera blend / activity)
    float groove_drift;   // 0..1  (micro-timing drift)
    float ghost_level;    // 0..1  (Ghost bed mix)
    float master_gain;    // 0..2  (linear output gain)
    uint32_t ghost_on;    // 0 or 1
    uint32_t tihai_on;    // 0 or 1 (3x cadence landing on Sam / beat 1)
    uint32_t scale_id;    // 0 = 12-TET Major, 1 = Minor, 2..18 = 17 Raags, 19 = Custom .scl
    uint32_t root_pc;     // 0..11 (Sa / tonic pitch class, 0 = C, 2 = D)
    uint32_t active_keep; // 0 = live, 1..4 = Keep slot
    uint32_t playing;     // Standalone transport play/stop (CLAP uses host transport)
    double bpm;           // Fallback BPM when DAW transport is absent
} MarrowParams;

// Per-block host transport state passed into marrow_process.
typedef struct {
    double bpm;
    double bar_pos_beats;   // Musical position in quarter notes
    double song_pos_beats;
    uint32_t is_playing;
    uint32_t has_transport; // 1 in DAW with valid transport, 0 in Standalone/free-run
    uint32_t sig_num;       // Time signature numerator (default 4)
    uint32_t sig_den;       // Time signature denominator (default 4)
} MarrowTransport;

// Sample-accurate MIDI/trigger event for marrow_process.
typedef enum {
    MARROW_EV_NOTE_ON   = 1, // Keep 1-4 (C1..D#1), New Phrase (E1), New Sounds (F1), Tihai (F#1)
    MARROW_EV_NOTE_OFF  = 2,
    MARROW_EV_KEEP_TRIG = 3, // Quantized Keep slot switch
} MarrowEventKind;

typedef struct {
    uint32_t sample_offset;
    uint32_t kind;
    int32_t  key;           // MIDI note or slot index
    float    velocity;
} MarrowHostEvent;

// Export request kind for Drag WAV / Stems / MIDI.
typedef enum {
    MARROW_EXPORT_WAV   = 0, // Stereo 24-bit WAV of active phrase
    MARROW_EXPORT_STEMS = 1, // 3 stereo WAVs: drums, tonal, texture (incl. chimera/ghost)
    MARROW_EXPORT_MIDI  = 2, // Multi-track SMF (.mid) with slice/pitch triggers
} MarrowExportKind;
```

### 4.2 Exported Functions (`@export("marrow_*")`)

```c
// --- Lifecycle & ABI check (main thread) ---
uint64_t       marrow_params_size(void);
MarrowEngine  *marrow_create(double sample_rate, uint32_t max_block_frames);
void           marrow_destroy(MarrowEngine *eng);
void           marrow_activate(MarrowEngine *eng, double sample_rate, uint32_t max_block_frames);
void           marrow_reset(MarrowEngine *eng);

// --- Real-time audio thread ONLY (@budget(max_heap_allocs: 0)) ---
// Non-interleaved stereo out_l/out_r (CLAP native); Standalone wrapper de-interleaves or interleaves.
void marrow_process(
    MarrowEngine          *eng,
    float                 *out_l,
    float                 *out_r,
    size_t                 frames,
    const MarrowTransport *transport,
    const MarrowHostEvent *events,
    size_t                 event_count
);

// --- Parameter publishing (main thread -> RT thread via lock-free 3-slot exchange) ---
void marrow_publish_params(MarrowEngine *eng, const MarrowParams *params);

// --- Background worker thread ONLY (never called from RT thread) ---
// Ingests decoded stereo interleaved f32 PCM from ExtAudioFile, extracts descriptors & onsets.
// Returns assigned pool sample_id (>= 0) or < 0 on error.
int32_t marrow_ingest_sample(
    MarrowEngine *eng,
    const uint8_t *name_utf8, size_t name_len,
    const uint8_t *path_utf8, size_t path_len,
    uint64_t       mtime_ns,
    const float   *pcm_interleaved, size_t pcm_floats, // frames * 2
    uint32_t       sample_rate
);

// Loads a custom Scala .scl file text into scale_id = 19. Returns 0 on success.
int32_t marrow_load_scl(MarrowEngine *eng, const uint8_t *scl_utf8, size_t scl_len);

// Recasts up to 24 layers from the pool (respecting Held layers), regenerates phrase,
// runs offline Spectral Chimera + Ghost STFTs, and atomically publishes the new PhraseSnapshot.
// `mode`: 0 = New Phrase (keep samples), 1 = New Sounds (recast non-held), 2 = Rebuild Chimera/Ghost only.
int32_t marrow_generate(MarrowEngine *eng, uint32_t mode, uint64_t seed);

// Must be called periodically on main/worker thread to free retired PhraseSnapshots
// once RT thread's seen_epoch has moved past them.
void marrow_gc_retired(MarrowEngine *eng);

// --- UI bridge (main thread, 30 Hz poll matching bandbank-clap) ---
// Writes UTF-8 JSON into `out_buf`, returns bytes written (or < 0 if buffer too small).
int32_t marrow_ui_info_json(MarrowEngine *eng, uint8_t *out_buf, size_t cap);
int32_t marrow_ui_poll_json(MarrowEngine *eng, uint8_t *out_buf, size_t cap);

// Handles discrete UI actions: hold layer, toggle step-FX, undo/redo, save/recall Keep 1-4,
// pick Raag/Sa, toggle Ghost/Tihai, preview slice.
int32_t marrow_ui_action(MarrowEngine *eng, const uint8_t *json_utf8, size_t len);

// --- DAW state serialization (main thread) ---
int32_t marrow_state_save(MarrowEngine *eng, uint8_t *out_buf, size_t cap);
int32_t marrow_state_load(MarrowEngine *eng, const uint8_t *data, size_t len);

// --- Offline export (background worker thread) ---
// Renders active phrase (1, 2, or 4 bars) into `dir_utf8` and writes newline-separated
// output file paths into `out_paths_utf8`. Returns bytes written or < 0 on error.
int32_t marrow_export(
    MarrowEngine  *eng,
    uint32_t       export_kind, // MarrowExportKind
    uint32_t       bars,
    const uint8_t *dir_utf8, size_t dir_len,
    uint8_t       *out_paths_utf8, size_t out_cap
);
```

---

## 5. Background Worker Queue & Lock-Free Swap

### 5.1 What Runs Where

| Thread | Responsibilities | Constraints |
|---|---|---|
| **Audio RT Thread** | `marrow_process`: reads active `PhraseSnapshot` + `MarrowParams` slot, advances 24-layer step clock, triggers varispeed voices (`hermite4`), runs lightweight real-time Step-FX (`r`, `s`, `f`, `c`, `d`, `b`) and `SidechainDucker`, mixes Ghost bed, applies soft limiter. | Zero allocs, zero locks, zero I/O. |
| **Main / UI Thread** | `WKWebView` 30 Hz `NSTimer` polling `marrow_ui_poll_json`, forwarding JS knob drags to `marrow_publish_params` + CLAP host param flush, triggering `NSOpenPanel` and `NSDraggingSession`, calling `marrow_gc_retired`. | Never blocks on decode or STFT. |
| **Background Worker Queue** (`com.maahir.marrow.worker`, serial GCD queue) | 1. Recursive folder scan (`.wav`, `.aif`, `.aiff`, `.mp3`, `.m4a`, `.flac`, `.ogg`).<br>2. `ExtAudioFile` decode to stereo `f32` interleaved (48 kHz target, capped at 30 s per file to bound RAM).<br>3. `marrow_ingest_sample` (centroid, transient sharpness, `YinDetector` pitch, onset map, local cache).<br>4. `marrow_generate` (role cast, sequencer pattern, **offline Spectral Chimera STFT**, **offline Ghost bed STFT**).<br>5. `marrow_export` (offline WAV / Stems / MIDI render). | Coalesces rapid "New Phrase" / "New Sounds" clicks (latest request wins, stale jobs cancelled via atomic job counter). |

### 5.2 Offline Spectral Chimera & Ghost STFT Pipeline (0 ms RT Latency)
Running STFTs on the worker thread keeps real-time latency at **0 samples**:
1. **Spectral Chimera (`engine/src/chimera.blood`):**
   - Uses `N = 2048`, `hop = 512`, Hann window (`audio.hann_window`), and `audio.fft_radix2_inplace` / `ifft_radix2_inplace`.
   - Picks two complementary active layers `A` and `B` (e.g., tonal + percussive, or two tonal layers) and synthesizes a stereo `f32` buffer into a dedicated RAM Chimera layer (~10–30 ms offline):
     - **Cross-Synthesis:** `|X_A(k)|` smoothed spectral envelope or transient gain × `X_B(k)` harmonic spectrum.
     - **Mid-Slice Morph (A → B):** frame-by-frame `t ∈ [0, 1]` log-magnitude + phase-locked interpolation across the slice.
     - **Spectral Intersect:** `sqrt(|X_A(k)| * |X_B(k)|)` preserving only shared harmonics.
2. **Ghost Spectral Bed (`engine/src/ghost.blood`):**
   - Averages magnitude spectra across active tonal layers, gently shapes bins toward active Raag/scale frequencies (with Sa/Pa emphasis), randomizes phases per frame (PaulStretch-style), overlap-adds into a seamless crossfaded 2–4 bar stereo loop buffer in RAM.
   - RT thread simply plays this pre-rendered loop buffer with a smooth gain ramp when `ghost_on` toggles.

### 5.3 Safe Memory Retirement (2-Hazard-Pointer Hot-Swap)
To ensure the RT thread never reads a freed `PhraseSnapshot` (even across a multi-block 10 ms equal-power crossfade or when the DAW pauses audio indefinitely while the user generates new phrases):
1. Worker publishes each new immutable `PhraseSnapshot` (owning pre-rendered Chimera/Ghost PCM and Keep 1–4 slots) via `_Atomic(MarrowSnapNode *) g_active_snap` (`release`).
2. RT pins its active snapshot in `g_hp[hp_active_idx]` and any fading-out snapshot in `g_hp[hp_active_idx ^ 1]` (`seq_cst`, bounded 2-try wait-free adoption; steady-state fast path is a single `acquire` load).
3. `marrow_gc_retired` sweeps the worker-only retired list after a `seq_cst` fence and frees any node not equal to `g_active_snap`, `g_hp[0]`, or `g_hp[1]`. Peak live snapshots never exceed **3** after a sweep, **4** while a new one is being built (full protocol and crossfade math in [docs/DSP_RESEARCH.md](DSP_RESEARCH.md) §4.4).
*(Continuous `MarrowParams` knob drags keep the simpler lock-free 3-slot copy exchange from `achudio-mini/native/bridge.m`.)*

---

## 6. Shells: CLAP, VST3, Standalone, UI & Drag-Out

### 6.1 CLAP Shell (`shell/clap/marrow_clap.c`)
Follows the proven pattern in `~/Code/bandbank-clap/src/bandbank.c`:
- Exports `clap_entry` with `CLAP_PLUGIN_FEATURE_INSTRUMENT` + `CLAP_PLUGIN_FEATURE_SAMPLER`.
- Extensions: `audio_ports` (0 in, 1 stereo out), `note_ports` (1 MIDI in for Keep 1–4 / New Phrase / New Sounds / Tihai triggers), `params` (maps the 5 Hollow Slit knobs + Groove/Ghost/Tihai/Scale/Root/Keep to host-automatable CLAP params), `state` (`marrow_state_save`/`load`), `gui` (`CLAP_WINDOW_API_COCOA`).
- Reads `process->transport` (`CLAP_TRANSPORT_HAS_TEMPO`, `CLAP_TRANSPORT_IS_PLAYING`, `song_pos_beats`, `bar_start`) into `MarrowTransport` every block.

### 6.2 VST3 Shell (`shell/vst3/`)
Wraps `build/Marrow.clap` using `~/Code/clap-vst3` (`clap-wrapper` v0.17.0, MIT, arm64) by adding one line to `plugins.cmake` (or a local CMake wrapper targeting `build/Marrow.clap`):
```cmake
vst3_plugin(Marrow ${C}/marrow/build/Marrow.clap com.maahir.marrow)
```

### 6.3 Standalone Mac `.app` (`shell/standalone/marrow_standalone.m`)
- ~200 lines of Objective-C hosting `NSWindow` + the exact same `marrow_gui_mac.m` `WKWebView` controller.
- CoreAudio `kAudioUnitSubType_DefaultOutput` callback calling `marrow_process` (interleaving `out_l`/`out_r` into CoreAudio's stereo float buffer), with `pthread_introspection_hook_install` installed before `AudioOutputUnitStart`.
- Supports `NSOpenPanel` folder picker + drag-and-drop folders/samples/`.scl` files onto the window.

### 6.4 Shared `WKWebView` & `NSDraggingSession` (`shell/shared/marrow_gui_mac.m`)
- Follows `~/Code/bandbank-clap/src/gui_mac.m`:
  - Version-prefixed ObjC class names (`MRRW01WebView`, `MRRW01Handler`, `MRRW01Controller`) to avoid Objective-C namespace collisions inside DAW hosts.
  - `acceptsFirstMouse: YES`, `acceptsFirstResponder: NO` + forwarding `keyDown:`/`keyUp:`/`performKeyEquivalent:` to `nextResponder` so the DAW keeps spacebar play/stop.
  - `ui/index.html` compiled into `build/ui_html.h` via `xxd -i` (zero loose bundle resource dependencies).
  - 30 Hz `NSTimer` pushes `marrow_ui_poll_json` (`playStep`, active hits, firing layers, chimera readout, keep slot, params) into `window.marrow.tick(...)`.
- **Drag-out WAV / Stems / MIDI:**
  - When `marrow_generate` finishes a phrase (or on pointerdown over the `drag wav · stems · midi` ledger tab), the worker renders the requested artifact(s) into `NSTemporaryDirectory()/marrow-export/<phrase-slug>/`.
  - On drag initiation from JS (`window.webkit.messageHandlers.marrow.postMessage({t:"drag", kind:"wav"|"stems"|"midi"})`), `MRRW01Controller` creates `NSDraggingItem`s backed by the rendered `NSURL` file URLs and calls `[webView beginDraggingSessionWithItems:items event:NSApp.currentEvent source:self]`, dropping real WAV/Stem/MIDI files straight into Bitwig, Ableton, or Finder.

### 6.5 Code Signing
All Mac bundles (`Marrow.clap`, `Marrow.vst3`, `Marrow.app`) are signed with Maahir's Developer ID certificate in the keychain (never ad hoc `-`):
```sh
codesign --force --options runtime --timestamp --sign "Developer ID Application: Maahir Bharat Ram (TZ2L7GL263)" "$BUNDLE"
codesign --verify --deep --strict "$BUNDLE"
```

---

## 7. v1 Build Milestones (Opus 5.6 Kickoff Plan — 31 Dec)

Before starting M1, run the **Top 3 Numerical Spikes** in [docs/DSP_RESEARCH.md](DSP_RESEARCH.md) §5 (~15–30 min total):
1. **Blood `pkg/audio` FFT & Window Audit:** verify `fft_radix2_inplace` scaling, `hann_window` periodicity, 2-real-in-1-complex stereo packing accuracy, and arm64 runtime for 100× `2048`-pt / `8192`-pt transforms.
2. **`YinDetector` + Raag `.scl` Calibration:** verify `YinDetector.clarity`/`threshold` on 50–300 ms clips and confirm `u:true` active-swara masking + `Malkauns`/`Marwa` missing-`Pa` handling.
3. **2-Hazard-Pointer TSan & Step-FX Stability:** 10,000-swap + paused-RT TSan stress test (peak live snapshots ≤ 3) plus `+24 dBFS` overload tests for Jawari ADAA1 and Comb `c`.

Each milestone is self-contained, testable offline before moving on, and reviewed once by Fable 5.2 before landing.

| # | Milestone | Key Deliverables | Verify Gate |
|---|---|---|---|
| **M1** | **Blood Engine Skeleton & Scales** | `engine/package.blood`, `scales.blood` (12-TET + all 17 Raags from `~/Code/sound-design/scales/` + `.scl` parser + Sa/Pa gravity), `analysis.blood` (centroid, sharpness, `YinDetector`, onset slicing), `pool.blood` (role casting + cache). | `blood test` passes for `.scl` parsing, Raag ratio accuracy, pitch detection on synthetic sine/pluck, and onset slicing. |
| **M2** | **Sequencer, Varispeed & Step-FX** | `sequencer.blood` (24-layer grid, density/break/size/pitch, groove drift, Tihai 3× → Sam, Hold, Keep 1–4, Undo), `step_fx.blood` (`r`, `s`, `f`, `c`, `d`, `b` + `SidechainDucker`), `@budget(max_heap_allocs: 0)` `marrow_process`. | `blood test` renders deterministic WAVs for straight, Tihai, and Step-FX phrases; `audio.Buffer.all_finite` true; 0 RT heap allocs enforced by compiler. |
| **M3** | **Offline Spectral Chimera, Ghost & Export** | `chimera.blood` (Cross-Synth, A→B Morph, Intersect via `audio.fft_radix2_inplace`), `ghost.blood` (PaulStretch blurred bed), `export.blood` (WAV + 3 Stems + SMF MIDI). | `blood test` verifies non-silent finite Chimera & Ghost buffers, seamless Ghost loop boundary, and valid WAV/MIDI headers. |
| **M4** | **C FFI Staticlib + Standalone `.app`** | `ffi.blood` (`--emit staticlib --emit-header --rt-prefix marrow_rt`), `marrow_decoder.m` (`ExtAudioFile`), `marrow_worker.m`, `marrow_gui_mac.m`, `marrow_standalone.m`, `ui/index.html` wired to live engine. | `./build.sh standalone` produces Developer ID-signed `Marrow.app`; loads a real sample folder, plays audio with 0 RT allocs, swaps palettes (Porcelain + Blush / Light Bone / Dark Marrow), exports WAV/Stems/MIDI. |
| **M5** | **CLAP + VST3 Plugins & Drag-Out** | `shell/clap/marrow_clap.c`, `NSDraggingSession` drag-out WAV/Stems/MIDI, `clap-vst3` (`clap-wrapper`) VST3 build, DAW transport sync & MIDI triggers. | `./build.sh` builds & signs `Marrow.clap`, `Marrow.vst3`, `Marrow.app`; CLAP headless host test (`clap-validator` / C host harness) passes 0 RT allocs + state round-trip. |
| **M6** | **Polish & Fable 5.2 Review** | Edge-case hardening (empty folder, corrupt files, rapid New Phrase spam, sample-rate changes), final `CLAUDE.md` VERIFY table, Fable 5.2 full diff review. | Full `blood test` + CLAP host test + clean signed build of all 3 deliverables. |

---

## 8. Blood Ecosystem Notes & Optional Audit Tools (Read-Only Prep)

Checked `https://blood.so/api/v1/` (119 first-party packages, 3,527 indexed projects as of 28 Dec 2026) under Global Rule §12 (`std` → `pkg/` → `apps/` → third-party):

- **Dependency decision for v1: zero third-party Blood packages.** Blood's first-party `pkg/audio` (plus `pkg/abi` for C headers, and `pkg/flac` / `pkg/walk` if ever needed) alongside macOS `ExtAudioFile` covers all v1 needs cleanly. Writing our own ~100-line SMF MIDI writer (`export.blood`) and `.scl` parser (`scales.blood`) is simpler and safer than taking unaudited external deps.
- **Read-only community references on `blood.so`** (do not install or depend on without Maahir's yes + full code audit + pinned commit):
  - `staltz/luup` (MIT) & `gmlewis/blood-clap` (Apache-2.0): Blood-powered CLAP plugin & C-ABI harness patterns (useful reference if any CLAP/staticlib edge case arises).
  - `guardedairplane/blood-fft` (MIT): reusable-plan FFT in Blood (fallback reference only if `pkg/audio.fft_radix2_inplace` ever bottlenecks offline Chimera/Ghost STFTs).
  - `my-name-is-yu/librosa-blood` (ISC) & `artimath/overvoice` (MIT): spectral feature extraction and local MIDI/WAV reference implementations.
- **Optional offline dev/audit tools** (noted from `ItIsCuthNotCup/bloodbag` — **do not install** `bloodbag` itself or its `AGENTS.md`, and do not install any tool below without Maahir's yes):
  - `anveld-dev/bandage` (MIT): offline dead-code, unused-dep, import-cycle, and complexity analyzer for Blood workspaces (handy before M6 review).
  - `hashgraph-online/blood-scanner` (Apache-2.0, **offline binary only**, `caps: [.Fs]` — never run `-online` or `-list` which phone home to `hol.org`): verifies offline `caps` (no `.Net`) and FFI symbol boundaries.
  - `AndreaGriffiths11/blood-mcp` (MIT, source-build only): Blood compiler diagnostics MCP.
  - Hygiene checklist: audit `caps` and `ffi.symbols` in `package.blood`, and keep `.blood/` cache directories out of git (`.gitignore`).

---

## 9. Build, Test & Packaging Patterns (from `anomalyco/switchblade`)

Read-only takeaways from `anomalyco/switchblade` (MIT, native macOS Blood GUI app) for Marrow's build/test/packaging setup:

- **`.Leaf` batching for `*_tests.blood`:** In `engine/package.blood`, keep all engine modules in one namespace (`marrow`) and split tests into a `.Leaf` batch so test edits never invalidate compilation of the main engine batch:
  ```blood
  batches: [
      Batch { name: "marrow", include: ["src/*.blood", "src/**/*.blood"], exclude: ["src/*_tests.blood", "src/**/*_tests.blood"] }
      Batch { name: "tests", marks: [.Leaf], include: ["src/*_tests.blood", "src/**/*_tests.blood"] }
  ]
  ```
- **Stage build outputs outside `.app` / `.clap` bundles before `codesign`:** Blood writes a sidecar `.publish.lock` file next to `-o OUT`, and `codesign --verify --deep --strict` rejects unsigned files inside `Contents/MacOS/`. Build to a staging path in `build/`, remove `*.publish.lock`, then `mv -f` the binary into `Contents/MacOS/` before signing with Maahir's Developer ID certificate.
- **Explicit pinned toolchain & `BLOOD_STD_STORE`:** Put the pinned `0.0.25` binary path (`~/.blood/toolchains/v0.0.25/blood`) and `BLOOD_STD_STORE` (`~/.blood/toolchains/v0.0.25/std-store`) in a small `scripts/toolchain.sh` sourced by `build.sh` and test scripts so builds never drift across toolchains. (Switchblade tracks `0.0.26`; Marrow stays pinned to `0.0.25` per `CLAUDE.md` and Global Rule §12 until Maahir approves any upgrade.)
- **Swappable test services & CoreAudio note:** Switchblade's `AppLive` / `AppTest` effect-service split is a good pattern for keeping Marrow's descriptor cache and export tests 100% deterministic in `blood test`. Its `src/audio/` module is a CoreAudio device-enumeration/switcher rather than a real-time DSP callback, so Marrow's real-time audio path stays on the zero-alloc C/ObjC `AudioOutputUnit` + Blood `staticlib` architecture (with Switchblade's `AudioDevice` + `uid_hash` pattern available as a reference if Standalone ever adds an output-device picker).
