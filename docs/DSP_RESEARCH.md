# Marrow — DSP Research & Implementation Reference

> Research from before the build. The raags and their terms were taken out of Marrow on 1 January 2027: `docs/TUNING.md` has what replaced them.

Concrete math, parameter defaults, Blood 0.0.25 `pkg/audio` reuse, edge-case traps, and citations for Marrow's hardest DSP subsystems. Synthesized ahead of the v1 build from four dedicated research passes covering offline Spectral Chimera, offline Ghost Spectral Bed, MIR/slicing/role casting, and real-time Step-FX + lock-free buffer hot-swap.

> **Shared Blood 0.0.25 `pkg/audio` primitives reused across all sections:**
> `audio.fft_radix2_inplace`, `audio.ifft_radix2_inplace`, `audio.hann_window`, `audio.PV_FFT_N` (`2048`), `audio.PV_HOP` (`512`), `audio.YinDetector` (`PitchReading { hz, clarity }`), `audio.Buffer.onset_frame`, `audio.hermite4`, `audio.hermite_tap`, `audio.CytomicSvf`, `audio.AllpassStage`, `audio.HalfbandPoly`, `audio.SidechainDucker`, `audio.tanh7`, `audio.clamp_f32`, `audio.denorm_guard`, `audio.fast_sin01`, `audio.wrap01`, `audio.tau_ms_coeff`, `audio.rng_bipolar`, `audio.apply_true_peak_limiter`.

---

## 1. Offline Spectral Chimera (`engine/src/chimera.blood`)

Runs on the background worker thread (~10–30 ms target budget on Apple Silicon for `0.25–2.0 s` stereo slices at `48 kHz`), writing a finished stereo `f32` buffer into RAM (**0 ms RT latency**).

### 1.1 Shared STFT Framing, COLA & 2-for-1 Stereo Packing
- **Framing:** Single-resolution `N = 2048`, `H = 512` (75% overlap, `42.67 ms` window, `10.67 ms` hop, `Δf = 23.44 Hz` @ 48 kHz). Costs only `1.10×` the FLOPs of `1024/256` while doubling bass resolution.
- **Window & COLA:** Periodic Hann `w[n] = 0.5(1 - cos(2πn/N))` for both analysis and synthesis (`w_a = w_s`) gives exact COLA sum `1.500000` at `H = N/4`. Always accumulate `w_sum[t] += w_a[i]·w_s[i]` and divide `out[t] /= max(w_sum[t], 1e-6)` to eliminate boundary droop automatically. **Never** use `w_a = w_s = Hann` at `H = N/2` (6 dB AM ripple); if halving frame count for `2.0 s` slices, switch to periodic `√Hann` at `H = N/2` (exact COLA `= 2.0`).
- **Zero-phase centering:** Rotate each windowed frame by `N/2` (`fftshift`) before `fft_radix2_inplace` and un-rotate after `ifft_radix2_inplace`. Skipping this flips phase by `π` between adjacent bins and breaks both phase-locking and RTPGHI gradients.
- **2-real-in-1-complex stereo packing (2× speedup, exact):** Pack `z[n] = x_L[n] + i·x_R[n]` into one complex FFT `Z[k]` (`6 → 3` FFTs/frame):
  - Unpack (`0 ≤ k ≤ N/2`, `j = (N - k) mod N`):
    `X_L[k] = 0.5 * ((Zr[k] + Zr[j]) + i*(Zi[k] - Zi[j]))`
    `X_R[k] = 0.5 * ((Zi[k] + Zi[j]) + i*(Zr[j] - Zr[k]))`
  - Repack for IFFT: `Z[k] = (XLr[k] - XRi[k]) + i*(XLi[k] + XRr[k])`, `Z[N-k] = (XLr[k] + XRi[k]) + i*(XRr[k] - XLi[k])` → `x_L = Re(z)`, `x_R = Im(z)`.
- **Stereo linking:** Compute one shared control magnitude `|X_ctrl[k,n]| = sqrt(0.5 * (|X_L|² + |X_R|²))`. Never run independent phase reconstruction on L and R (causes hollow phase tearing and mono comb-filtering).

### 1.2 Phase Reconstruction: Source Phase vs Frame-by-Frame RTPGHI
- **Cross-Synthesis:** Keep Layer B's exact complex stereo phase (apply identical positive real gain ratio to `X_{B,L}` and `X_{B,R}`). Zero phase artifacts, preserves B's exact ITD/ILD.
- **Mid-Slice Morph & Spectral Intersect:** Use **Průša & Holighaus (2017) RTPGHI** with centered offline log-magnitude gradients on Mid magnitude `|X[m, n]|` (zero-phase centered):
  1. `L[m, n] = ln(max(|X[m, n]|, tol · M_max))`, `tol = 1e-6` (−120 dB relative).
  2. Window constant `γ = C_g · N²` with `C_g = 0.25645` (periodic Hann):
     - `t_Δ[m, n] = 2π H m / N + (H·N / γ) · 0.5·(L[m+1, n] - L[m-1, n])`
     - `f_Δ[m, n] = -(γ / (H·N)) · 0.5·(L[m, n+1] - L[m, n-1])`
  3. Integrate frame-by-frame using a preallocated fixed binary max-heap (capacity `2·(N/2 + 1) = 2050`, zero allocs), popping highest-magnitude resolved bins and propagating via trapezoidal rule (`φ[m,n] = φ[m,n-1] + 0.5*(t_Δ[m,n-1] + t_Δ[m,n])`, and symmetrically ± along `m` with `f_Δ`). Assign random phase `[-π, π]` below `tol · M_max`.
  4. Preserve stereo by carrying the winning source's smoothed inter-channel phase difference `Δφ_LR = φ_L - φ_R` (mono-safe `< 120 Hz`).
  - *Why RTPGHI over Laroche & Dolson IPL:* Naturally preserves sharp impulses via exact vertical `f_Δ` group delay without needing transient-reset heuristics, eliminates bin-to-bin switching chatter in Intersect, and costs only `~1.5–3 ms` for 1.0 s in pure `f32`.

### 1.3 Mode 1: Cross-Synthesis (Contour of A → Spectrum of B)
- **Method:** **Subsampled Iterative True Envelope** (Röbel & Rodet 2005) — hugs upper spectral peaks without LPC all-pole whistles or standard cepstral mean-muffling.
  1. Floor `A_0[k] = ln(max(|X_{A,ctrl}[k]|, 1e-4 · max_m |X_A[m]| + 1e-12))`, **subsampled to `N_ceps = 512`** (cuts TE FFT cost ~5×).
  2. **Quefrency order `O`** tied to `YinDetector` on A (prevents vocoder pitch buzz):
     `O = clamp(floor(0.5 · sr / F0_A), 16, 48)` if `clarity_A >= 0.5`, else `32` (`0.67 ms` @ 48 kHz).
  3. Iterate `I_max = 6` times (stop early if `max_k(A_0 - C_i) < 0.115`, i.e., `< 1 dB`):
     - `c = Re(IFFT(A_i))` → multiply by **Hamming lifter** `w_L[q] = 0.54 + 0.46·cos(πq/O)` for `1 ≤ q ≤ O`, `0` for `q > O` (mirrored symmetrically) → `C_i = Re(FFT(c_lift))` → `A_{i+1} = max(A_0, C_i)`.
  4. Linearly interpolate `C_final` back to `1025` bins and exponentiate: `E_A[k] = exp(C_final[k])`. Repeat on B with `O_B = 24` to get `E_B[k]`.
- **Anti-mud B-whitening (`β = 0.75`):**
  `X_CS,ch[k, n] = X_B,ch[k, n] · E_A[k, n] / max(E_B[k, n], 1e-2 · max_m E_B[m])^β` (zero DC `k=0` and Nyquist `k=N/2`).
- **Post-IFFT transient imprint (kills STFT pre-echo on drum A → pad B):** Extract fast amplitude envelope `a_env[t]` from `x_A[t]` (one-pole follower: `2 ms` attack, `40 ms` release, peak-normalized) and apply `y[t] = y_STFT[t] · ((1 - η) + η · a_env[t])`, `η = 0.75` for percussive A (`0.25` for tonal A).

### 1.4 Mode 2: Mid-Slice Morph (`A → B`, `t ∈ [0, 1]`)
- **Method:** **Peak-Grouped 1D Optimal Transport** (Audio Transport, Henderson & Solomon 2019) — partials glide smoothly in pitch instead of creating mid-morph `-6 dB` spectral holes or dual-voice crossfades.
  1. Partition `|X_{A,ctrl}|` and `|X_{B,ctrl}|` into local peak regions `[lo_p, hi_p]` with L1 mass `m_p` and parabolically refined center frequency `f_p` mapped to `u(f) = ln(f + 60)`.
  2. Two-pointer `O(|P_A| + |P_B|)` merge on normalized cumulative masses emits transport packets `(i → j, Δm)`.
  3. Destination frequency: `f* = exp((1 - t)·ln(f_i + 60) + t·ln(f_j + 60)) - 60`. Splat the dominant peak's entire main lobe template to `k* = f*·N/sr`, scaled to `Δm · E(t)`.
  4. **Anti-comb accumulation:** Sum overlapping packet magnitudes **in quadrature** `|X_out[k]| = sqrt(Σ mag_p[k]²)` (never blind complex sum of uncorrelated phases), then reconstruct Mid phase via **RTPGHI** and transport Side along the same map (attenuate Side `< 120 Hz`).
  5. **Transient bypass:** When frame flux `> 2.5×` running median or flatness `> 0.45`, blend toward time-aligned linear crossfade so drum attacks don't smear into laser chirps.

### 1.5 Mode 3: Spectral Intersect (`|A| × |B|`)
- **Anti-collapse formula** (solves dB-range doubling, miss-by-one-bin extinction, and phase chatter):
  1. Per-frame RMS-normalize linked magnitudes: `Ā[k] = |X_A| / (RMS_A + ε)`, `B̄[k] = |X_B| / (RMS_B + ε)`.
  2. **Local Gaussian soft dilation** (`σ_k = 1.5` bins, radius `r = 4`; optionally `clamp(0.015·k, 1.0, 4.0)` above 1 kHz):
     `Ã[k] = max_{|d|≤r} (Ā[k+d] · exp(-d² / (2σ_k²)))` (same for `B̃`).
  3. **Geometric mean × Dice-overlap penalty + spectral floor:**
     `G_raw[k] = (Ã[k]·B̃[k])^p · (2·Ã[k]·B̃[k] / (Ã[k]² + B̃[k]² + ε))^(γ_int / 2)`
     Defaults: **`p = 0.5`**, **`γ_int = 1.0`** (suppresses peak-vs-noise false matches by ~17 dB), spectral floor **`μ = 0.05`**:
     `|X_I[k, n]| = ((1 - μ)·G_raw[k] + μ·0.5·(Ā[k] + B̄[k])) · sqrt(RMS_A · RMS_B)`
  4. Reconstruct phase with **RTPGHI** (never average wrapped angles `0.5*(φ_A + φ_B)`).

### 1.6 Energy Normalization, Traps & Compute Budget
- **Normalization:** Global RMS match to `RMS_target = sqrt(RMS_A · RMS_B)` with **hard makeup gain cap `+24 dB`** and smooth fade to silence if `RMS_raw / RMS_target < -40 dB`, followed by `audio.denorm_guard` and `audio.apply_true_peak_limiter` at `-1.0 dBFS`.
- **Length mismatch (`len_A ≠ len_B`):** Align to `L = min(len_A, len_B)` (or loop shorter slice with 20 ms equal-power crossfade); pre-pad by `N/2` zeros so frame 0 aligns cleanly on sample 0; pad tail by `N` zeros and trim to `L` with 10 ms cosine fade-out.
- **arm64 compute budget (48 kHz, 2-for-1 packed, `N=2048, H=512`):** `0.25 s` → ~2–6 ms; `0.5 s` → ~4–12 ms; `1.0 s` → ~8–24 ms; `2.0 s` → ~16–45 ms (~10 MB peak reusable worker scratch). If `2.0 s` exceeds 30 ms, drop to `H = 1024` with `√Hann` or use a local 60-line precomputed-twiddle radix-2 FFT.

---

## 2. Offline Ghost Spectral Bed (`engine/src/ghost.blood`)

Synthesizes an organic, Burial/OPN/tanpura-like harmonic pad offline into a seamless **2-bar** (or 4-bar when BPM ≥ 110) stereo `f32` RAM loop (**0 ms RT latency**).

### 2.1 PaulStretch Framing & Power-COLA (Eliminating "Chug")
When per-frame phases are randomized (`φ ~ U[0, 2π)`), overlapping frames are uncorrelated, so output power follows **`Σ w²[n - mH]` (Power-COLA)**, not `Σ w`:
- **TRAP:** Periodic Hann at 2× overlap (`H = N/2`) has **3.01 dB** RMS modulation ripple at `sr / H` (the classic "helicopter/chug" artifact).
- **Recommended synthesis default:** **`N_s = 8192`**, **`H_target = 2048` (4× overlap, 75%)**, `Δf = 5.859 Hz` @ 48 kHz (`170.7 ms` window). Tightest adjacent Raag interval across Marrow's 17 `.scl` files is `70.67 cents` (`Raag_Bhairav`), resolved by 1 bin from `140.6 Hz` upward.
- **Window:** Periodic Hann (`audio.hann_window`) or PaulStretch `(1 - x²)^1.25` — **both yield 0.000 dB ripple** when normalized by exact `1 / sqrt(Σ w²[n])` during overlap-add.
- **Always zero `Im[0]` and `Im[N_s/2]`** (Hermitian symmetry) and avoid single-bin Dirac spikes (the Gaussian Raag mask naturally spreads peaks across 2–4 bins).

### 2.2 Transient–Residual Separation Before Averaging
Prevent percussive bleed/clicks in tonal layers from turning into broadband grey wash (`N_a = 4096`, `H_a = 1024`, 4× Hann):
1. **Spectral-flux frame gate:** Compute half-wave positive flux `F[t] = Σ max(0, |X_t[k]| - |X_{t-1}[k]|)`. Reject frame `t` if `F[t] > median(F) + 2.5 · 1.4826 · MAD(F)` (for clips `< 150 ms`, skip first 25–30 ms attack instead).
2. **HPSS-lite (FitzGerald 2010; Driedger et al. 2014):**
   - Horizontal median `H[t, k]` over `L_h = 11` frames; vertical median `P[t, k]` over `L_v = 13` bins.
   - Generalized Wiener harmonic mask: `M_H = H² / (H² + (1.5·P)² + 1e-12)`.
   - Collapse surviving frames to RMS harmonic profile per tonal layer, RMS-normalize each layer, blend weighted by `YinDetector.clarity`, and linearly interpolate from `N_a/2+1` to `N_s/2+1` bins.

### 2.3 Organic Raag / Key Spectral Masking (Anti-Metallic)
**Winner:** Soft spectral-bin Gaussian mask on `M̄[k]` before IFFT (reject harmonic combs and high-Q parallel SVF banks, which ring metallically).
1. **Active swaras only:** Use **only `u:true` active swaras** from `scales.blood` (not all 12 chromatic fill lines in `~/Code/sound-design/scales/*.scl`). Generate `f_{s,o} = f_Sa · r_s · 2^o` across `[45 Hz, 10 kHz]`.
2. **Sa/Pa gravity weights:** `Sa = 1.00`, `Pa = 0.85` (when present; omitted in Malkauns & Marwa), `Ma = 0.72`, other active swaras `= 0.60`. Below `110 Hz`, keep only `Sa/Pa/Ma` so low end stays drone-rooted.
3. **Hybrid bandwidth (fixes −28.5 dB bass bin-dropout trap):**
   - Pure constant-cents (`±30 c`) drops a `65.4 Hz` swara landing mid-bin at `N_s = 8192` by **−28.51 dB**! Pure ERB is too wide (`200–685 c`) and blurs adjacent shrutis.
   - Formula:
     `σ_target(f) = min(f · (2^(c/1200) - 1), 0.35 · ERB(f))` with `c = 35 cents`, `ERB(f) = 24.7·(4.37·f/1000 + 1)`
     `σ(f) = max(σ_target(f), 0.85 · Δf)` → worst-case half-bin bass dip shrinks from `−28.5 dB` to **`−1.5 dB`**.
4. **Soft floor (never zero between swaras):**
   `g_peak[k] = max_{s,o} (w_s · exp(-(f_k - f_{s,o})² / (2·σ(f_{s,o})²)))` (use **`max`**, never `sum`).
   `G_raag[k] = α + (1 - α) · g_peak[k]` with **`α = 0.25` (−12 dB floor)** to preserve warm Burial/tape atmosphere without hollow vocoder tubes.
5. **Anti-metallic tilt & band-limiting:** Soft 2nd-order HPF at `48 Hz`, warm spectral tilt `−2.0 dB/oct` (`(f/300)^(-0.33)` clamped at `60 Hz`), and 2nd-order Butterworth LP magnitude rolloff at **`f_c = 4.5 kHz`**.

### 2.4 Stereo Decorrelation, Circular Loop Seam & Compute Budget
- **Mono-compatible stereo:** Same `M̄[k]` on L & R. Below `180 Hz`: `φ_L = φ_R ~ U[0, 2π)` (strict mono). `180–450 Hz`: smoothstep `s = u²(3-2u)` blends `φ_R = φ_L + s·δ` (`δ ~ U[-π, π)`). Above `450 Hz`: independent random L/R phases (**zero mono comb-filtering**).
- **Exact seamless loop (zero crossfade needed):** For exact BPM loop length `L` samples, pick `M = round(L / 2048)`, place frames at `o_m = round(m · L / M)`, overlap-add **modulo `L`** into `out` and `g²`, then divide by `sqrt(g²[n])`. Sample `L-1` flows into sample `0` with `0.000 dB` ripple.
- **2× speedup (exact):** Because `X_L` and `X_R` are Hermitian-symmetric, pack `Z[k] = X_L[k] + i·X_R[k]` → single `ifft_radix2_inplace(Z)` gives `x_L = Re(z), x_R = Im(z)` (`1.55e-15` max error).
- **Budget & loudness:** 2 bars @ 120 BPM (`M = 94` packed 8192-pt IFFTs) = `50.1 MFLOP` → **`~10–25 ms`** on Apple Silicon (`1.46 MB` stereo RAM). Normalize to **`−18 dBFS` RMS** with `audio.tanh7` peak guard at `−3 dBFS`. At `96 kHz`, double `N_s = 16384` (or bake at `48 kHz` and resample in RT). If a folder has no tonal layers, fall back to a `−24 dBFS` Raag-masked texture bed or `ghost_ready = false` (never `NaN`).

---

## 3. Onset Slicing, Pitch Detection & Smart Role Casting (`analysis.blood`, `pool.blood`, `scales.blood`)

Zero ML models; 100% deterministic Blood DSP at 48 kHz on the background worker, cached to `~/Library/Caches/com.maahir.marrow/descriptors.bin`.

### 3.1 Onset Slicing (Böck & Widmer 2013 SuperFlux)
- **Preprocessing:** Phase-safe mono downmix (fall back to `0.5·(|X_L| + |X_R|)` if `rms(L+R) < 0.25·max(rms(L), rms(R))`) + 20 Hz single-pole DC blocker (`R = 0.99738`).
- **STFT & filterbank:** `N = 1024`, `H = 256` (`5.33 ms` hop @ 48 kHz), periodic Hann, triangular filterbank `24 bands/oct` from `30 Hz → 17 kHz` (~82–100 unique active bands, unit-area normalized). Use `N = 2048, H = 256` for soft bass/pads (`sub + low_mid > 0.70` and `crest < 14 dB`).
- **SuperFlux curve:** `Y[m,k] = ln(1 + 100·S[m,k])` (unit-peak input), frequency max-filter width `3` (`k-1..k+1`, suppresses vibrato), lag **`μ = 3` frames** (`16 ms`):
  `SF[m] = (1/M) · Σ max(0, Y[m, k] - Y_max[m - μ, k])`, normalized by `max(p98(SF), 0.05)`.
- **Peak picking & backtracking:** Adaptive local median threshold + `min_ioi = 50 ms` (`10` frames; overwrite prior peak if `SF_norm[m] > 1.5·SF_norm[m_prev]` so stick flams don't steal snare hits). Backtrack up to `25 ms` on a 64-sample RMS envelope until `rms <= 0.12·rms_peak` (stop if rising into prior tail), snap to upward zero-crossing within `±64` samples, and always apply `1.5 ms` fade-in / `4.0 ms` fade-out on stereo slices.
- **Auto slice mode:**
  - `dur < 350 ms` & `N_onsets ≤ 1` → `WHOLE_SHOT`
  - `N_onsets ≥ 3` & `IOI_cv ≤ 0.22` & `1.2 ≤ onset_rate ≤ 16 Hz` → `EQUAL_DIVISIONS` (4/8/16/32)
  - `N_onsets ≥ 2` & (`crest ≥ 12 dB` or `env_flatness < 0.72`) → `ONSET_SLICES`
  - `dur ≥ 800 ms` & (`N_onsets ≤ 1` or `env_flatness ≥ 0.72`) → `RANDOM_SEGMENTS` (15 ms cosine fades)

### 3.2 Short-Slice Pitch & Confidence (`audio.YinDetector`)
- **Adaptive window tiers** (critical: at `40 Hz` + `window=2048`, `YinDetector.span() = 67.7 ms`, which overflows a `50 ms` clip!):
  - `avail ≥ 120 ms`: `min_hz = 32.7`, `window = 2048` (`span ≈ 74 ms`)
  - `70–120 ms`: `min_hz = 55.0`, `window = 1024` (`span ≈ 39.5 ms`)
  - `35–70 ms`: `min_hz = 80.0`, `window = 768` (`span ≈ 28.5 ms`)
  - `< 35 ms`: skip (`is_pitched = false`)
- **Transient skip & aggregation:** Skip `t_skip = clamp(max(0.015, 0.15·dur), 0.015, 0.030) s` after peak (shrink to `8 ms` if clip `< 60 ms`), evaluate up to `5` overlapping frames above `-42 dBFS` (`d.threshold = 0.25`), take `rms · clarity²`-weighted median in `log2(hz)`, and compute `pitch_drift_cents` (early vs late) and `pitch_stability_cents` (std dev).
- **Octave guard:** On a zero-padded `4096`-pt FFT, drop `f0 → f0/2` if `E(0.5·f0) > 0.35·E(f0)` and `E(1.5·f0) > 0.15·E(f0)`; double `f0 → 2·f0` if `E(f0) < 0.08·max(E(2f0), E(4f0))` and `E(3f0) < 0.05·E(2f0)`; reject if `f0 > 1.8·centroid_hz`.
- **Pitched gate (`is_pitched = true` ONLY if ALL pass):**
  `best_clarity >= 0.72` AND `flatness_100_12k < 0.25` AND `pitch_stability_cents <= 65.0` AND `active_dur >= 25 ms`.
  *(Trap: compute Wiener spectral flatness strictly on **`100 Hz – 12 kHz`** — including `16–24 kHz` causes MP3 brickwall cutoffs to collapse SFM toward 0 and misclassify noisy MP3 hats/rain as pitched!)*

### 3.3 Smart Role Casting Decision Tree
Evaluate top-to-bottom on active-region descriptors (computed per-slice for loops so brickwall-limited loops don't fool `crest_db`):
1. **`LOW`:** `sub_ratio (20–120 Hz) >= 0.45` OR (`sub + low_mid >= 0.72` AND `centroid < 260 Hz`)
   - `LOW_PITCHED_BASS` (808/sub): `is_pitched` AND `28 ≤ hz ≤ 140` AND **`pitch_drift_cents < 90`** AND `decay_half_ms >= 130` (varispeed-snap OK)
   - `LOW_KICK` (acoustic/punchy kick): else (`ratio = 1.0` locked — kicks sweep 150–400 cents down)
2. **`TEXTURE`:** (`eff_dur >= 650 ms` AND `attack >= 22 ms` AND `crest < 14 dB`) OR (`eff_dur >= 1200 ms` AND `decay_half >= 450 ms` AND `sharpness < 0.08`)
   - `TEXTURE_DRONE` if `is_pitched && flatness < 0.18`; else `TEXTURE_NOISE`
3. **`PERCUSSIVE`:** `attack <= 12 ms` AND (`crest >= 11.5 dB` OR `decay_half <= 180 ms`)
   - `PERC_PITCHED` (bell/marimba/tabla) if `is_pitched && flatness < 0.15 && decay_half >= 55 ms`; else `PERC_UNPITCHED` (`ratio = 1.0` locked)
4. **`TONAL`:** `is_pitched && flatness < 0.25` → `TONAL_MELODIC`
5. **Fallback:** `TEXTURE_NOISE` if `eff_dur >= 450 ms && flatness >= 0.30`, else `PERC_UNPITCHED`.

### 3.4 Varispeed `.scl` Snapping & Sa/Pa Gravity
- **Active-swara mask & missing `Pa`:** All 17 files in `~/Code/sound-design/scales/*.scl` list 12 chromatic entries; `scales.blood` MUST mask to `u:true` from `shruti.js`. Two Raags omit `Pa` (`3/2`): **`Malkauns`** (fallback pillar `Ma` `4/3`) and **`Marwa`** (no `Pa`). For custom `.scl`, detect `pa_idx` within `±35 c` of `701.955 c`.
- **Period-general folding:** Fold `rel_cents = 1200·log2(detected_hz / sa_hz)` into `[0, P)` (`P = scale.period_cents`, `1200.0` for octave), compute shortest signed circular distance `d_i`, and choose active swara minimizing `cost(i) = |d_i| - g · bias(i)` (`bias(Sa) = 180 c`, `bias(Pa) = 110 c`, `bias(Ma if !has_pa) = 65 c`, `g ∈ [0, 1]`).
- **Role varispeed bounds:** `TONAL` `±7 st` (hard `±12 st` via `pitch_spread`, `[45, 4000 Hz]`), `PERC_PITCHED` `±7 st`, `LOW_PITCHED_BASS` **`±5 st`** (`[28, 130 Hz]`), `TEXTURE_DRONE` `±5 st`; unpitched locked at `1.0`. If upward `ratio > 1.35`, apply `audio.CytomicSvf` LP at `0.42 · sr / ratio` to prevent `hermite4` Nyquist foldover.
- **Binary Cache (`descriptors.bin`):** 32-byte header (`magic = "MRRWD100"`, `algo_version`, `record_size`, `record_count`, `onset_pool_count`, `header_crc32`) + fixed **128-byte `@repr(C)` `MarrowDescriptorRec`** per file (path hash, mtime, size, onset slice offset/count, role/subtype, pitch/spectral/envelope stats) + trailing `uint32_t` onset arena. ~880 KB for 5,000 samples, loads in `< 2 ms`, atomic write via `.tmp` + `rename`.

---

## 4. Real-Time Step-FX (`step_fx.blood`) & Lock-Free Hot-Swap

All Step-FX and snapshot reads run inside `@budget(max_heap_allocs: 0)` `marrow_process` with **0 ms dry latency** and preallocated per-voice / bus scratch rings.

### 4.1 Step-FX `b` — Jawari Buzz & Tape Stop
- **Jawari Buzz (curved sitar/tanpura bridge):**
  - Signal chain: `drive + bias` → `C¹` parabolic grazing-bridge shaper (**ADAA1 in `f64`** default; optional 2× `audio.HalfbandPoly` for heavy buzz) → `2× audio.AllpassStage` (`a1 ∈ [0.30, 0.55]`, `a2 ∈ [-0.45, -0.20]`) → RBJ high-shelf bloom (`fc = 2.2–4.5 kHz`, `0..+6.5 dB`, `S = 0.75`) → 12 Hz DC blocker (`dc_r = exp(-2π·12/sr)`) → `audio.tanh7(clamp(y / d_comp, -3, 3))`.
  - Piecewise shaper (`u = d·x + β`, `d = 1 + 2.5z`, `β = 0.05..0.15`, `θ = 0.15..0.22`, `k = 0.08..0.35`, `α = 0.75..0.95`):
    - `u ≥ -θ`: `f(u) = u`
    - `-θ - k < u < -θ`: `f(u) = u + (α / 2k)·(u + θ)²`
    - `u ≤ -θ - k`: `f(u) = u - α(u + θ) - αk/2`
    Subtract `f(β)` to center zero input; evaluate ADAA1 `(F(u_n) - F(u_{n-1})) / (u_n - u_{n-1})` in `f64` with midpoint fallback `f(0.5·(u_n + u_{n-1}))` when `|Δu| ≤ 1e-5`.
- **Tape Stop (varispeed inertia):**
  - Curve: `r(u) = (1 - u)^p`, `p = 2.1` (`T_stop ∈ [0.12, 0.90 s]`). Max insert ring delay `d_max = sr · T_stop · p/(p+1)` (`~29,264` samples at 48 kHz / 0.9 s → fits `cap = 32768`, clamped to `[2, cap-4]`).
  - Coupled `CytomicSvf` LP updated every 16 samples: `f_c(r) = 220 · (f_max / 220)^r`, `Q(r) = 0.707 + 0.35·(1 - r)`, plus 15 ms raised-cosine tail fade to exact zero.

### 4.2 Step-FX `c` — Metallic Comb / Formant Ping
- Fractional delay via `audio.hermite_tap` (`cap = 4096` @ 48 kHz, `8192` @ 192 kHz) tuned to active Raag swara `f0`, compensating for 1-pole loop lowpass phase delay `τ_lp(ω0) = (1/ω0)·atan(a·sin(ω0)/(1 - a·cos(ω0)))`:
  **Wrong as written: rings up to 200 cents sharp. Use the solver in section 5.1.**
  - Positive feedback (`g > 0`, tube/tanpura): `D = sr/f0 - τ_lp(ω0)`
  - Negative feedback (`g < 0`, hollow metallic gong): `D = sr/(2·f0) - τ_lp(ω0)`
  Smooth delay changes with 3–8 ms slew (`audio.tau_ms_coeff`).
- **T60-parameterized unconditional stability:** `g_mag = min(0.96, 10^(-3 / (f_cycle · T60)))`, loop order: `hermite_tap` → 1-pole LP (`damp_a`, `denorm_guard`) → 25 Hz DC blocker (`dc_r = 0.99673`) → `fb = audio.tanh7(clamp(g · dc_y, -3, 3))` → `ring[head] = denorm_guard(x_in + fb)`. Optional 2–3 parallel `CytomicSvf` BandPass formants (`[1.0, 1.498, 2.317]·f0`, `Q = 6..18`).

### 4.3 Step-FX `f` — Real-Time Freeze / Smear (0 ms Latency, Zero RT FFTs)
- Preallocated `RING_CAP = 8192` (`170 ms` @ 48 kHz) ring continuously records input while disengaged (0 ms pass-through).
- On trigger: zero-copy freeze (`writing = false`, `cap_end = head`), grain length `L ∈ [20, 60 ms]` (optionally snapped to integer multiple of `sr / f0` when pitched to stop beating).
- Two grains 180° out of phase (`φ1 = wrap01(φ0 + 0.5)`): use **Hann** (`sin²(πφ)`, constant amplitude) when `smear == 0`, and **half-sine** (`audio.fast_sin01(0.5·φ)`, constant power, zero −3 dB midpoint dip) when `smear > 0` or pitch-drifting. Offset R grain by `0.30·L` for free stereo width; 5–10 ms engage/release crossfade.

### 4.4 Lock-Free `PhraseSnapshot` Hot-Swap (2-Hazard-Pointer Protocol)
Upgrades the draft epoch-ring design in `ARCHITECTURE.md` to eliminate two real bugs: **(1) crossfade UAF** (freeing `old_snap` while a 10 ms crossfade spans 4 audio blocks) and **(2) DAW-paused overflow** (user clicking "New Phrase" 500× while DAW audio is stopped).
- **State:** One `_Atomic(MarrowSnapNode *) g_active_snap` (worker publishes with `release`), two `_Atomic(MarrowSnapNode *) g_hp[2]` hazard pins (RT pins active slot `g_hp[hp_active_idx]` and fade-out slot `g_hp[hp_active_idx ^ 1]` with `seq_cst`), and a worker-only `g_retired_head` intrusive list.
- **Fast path (99.9% of blocks):** 1 `acquire` load of `g_active_snap == rt->cur_snap` — zero fences, zero retries, wait-free.
- **Swap path (on New Phrase / New Sounds / Keep 1–4):** Never adopt a 3rd snapshot while `xfade_rem > 0`. Pin `cand` into `g_hp[next_idx]` (`seq_cst`), re-verify `g_active_snap == cand` (bounded to 2 retries → strictly wait-free), then run a **10 ms equal-power crossfade** (`g_out = fast_sin01(0.25·(1-u))`, `g_in = fast_sin01(0.25·u)`). Release old pin once `xfade_rem == 0`.
- **Worker GC (`marrow_gc_retired`):** After swapping `g_active_snap` and issuing one `seq_cst` fence, sweep `g_retired_head` and free every node where `node != g_active_snap && node != g_hp[0] && node != g_hp[1]`. Peak live snapshots **never exceed 3 after a sweep (4 while building, see 5.1)**, even if the DAW is paused indefinitely. On `clap_deactivate` / `AudioOutputUnitStop`, clear `g_hp[0..1]` and drain `g_retired_head`.
- *(Continuous `MarrowParams` knob drags keep the simpler 3-slot atomic copy exchange from `achudio-mini/native/bridge.m`.)*

---

## 5. Top 3 Numerical Spikes to Run First on 31 Dec

Before writing full M1–M3 modules, run these three small, fast `blood test` / C verification spikes (~15–30 min total) to lock down all platform assumptions:
1. **Blood `pkg/audio` FFT & Window Audit:** Verify `audio.fft_radix2_inplace` / `ifft_radix2_inplace` scaling (`1/N` vs unscaled), whether `audio.hann_window(N)` is periodic or symmetric, round-trip accuracy of 2-real-in-1-complex stereo packing, and wall-clock time of 100× `2048`-pt and `8192`-pt transforms on this Mac (decides immediately whether `pkg/audio` FFT meets the 10–30 ms budget or needs a 60-line precomputed-twiddle FFT).
2. **`YinDetector` + Raag `.scl` Calibration Spike:** Verify `audio.YinDetector.detect` `clarity`/`threshold` mapping on 50–300 ms synthetic sine, pluck, 808, and snare clips; confirm `Malkauns`/`Marwa` missing-`Pa` and `u:true` active-swara masking produce exact just-intonation ratios with zero bass-bin dropout in the Ghost mask.
3. **2-Hazard-Pointer TSan & Step-FX Stability Spike:** Run a 10,000-swap + paused-RT C/TSan stress test confirming 0 data races, 0 leaks, and peak live snapshots `≤ 3`; run `blood test` impulse/overload sweeps (`+24 dBFS`) on Jawari ADAA1 and Comb `c` confirming `all_finite` and `±1 cent` tuning accuracy.

### 5.1 Results (31 Dec 2026, M5 Pro, Blood 0.0.25)

Code and tests: `spikes/dsp/`. **Where this section disagrees with sections 1 to 4, this section wins.** Sounds were synthetic, so real samples still need checking in M1.

**Spike 1, FFT: correct, but use our own planned version.**
- Forward is unscaled with `exp(-iwn)`, inverse divides by `N`. `hann_window` is periodic, and its squares sum to 1.5 at 75% overlap. Error against an f64 DFT is about 4e-7. Two-real-in-one-complex packing round-trips within 2e-6.
- `pkg/audio` works out its twiddles again on every call. `Plan` in `spikes/dsp/src/fft.blood` does it once and is about twice as fast:

| Points | `pkg/audio` | `Plan` |
|---|---|---|
| 512 | 11 us | 5 us |
| 2048 | 49 us | 26 us |
| 8192 | 223 to 250 us | 116 to 143 us |

- Estimate from those times, FFTs only: cross-synthesis of 1.0 s takes about 39 ms with `pkg/audio` and 20 ms with `Plan`. The 2-bar Ghost bed takes about 21 to 23 ms and 11 to 13 ms.

**Spike 2, pitch and raags: works, with one trap.**
- Sine and pluck read within 5 cents from 50 to 300 ms with clarity above 0.99. Snare and hat return nothing. All 17 raags match their ratios, and snapping never lands on an unused note, including Pa in Malkauns and Marwa.
- **TRAP:** a note below the window's `min_hz` comes back as `min_hz` itself, looking certain. A 49 Hz 808 lasting 100 ms read as 55.01 Hz with clarity 0.95 and no drift, so it passed every gate in section 3.2. Throw the whole reading away if any frame is under `1.03 * min_hz`.
- A kick has clarity above 0.9 too. Only its drift gives it away, so the drift gate must stay.
- One `detect` at the longest window takes 3.6 ms, so five frames take 18 ms per long slice, about 90 s for 5,000 long samples. M1 should run the low tier on a downsampled copy.
- Ghost mask: the deepest hole is -1.5 dB (-28 dB without the low-end minimum), as predicted. Notes 70.67 cents apart only separate above about 200 Hz, and 90 cents above 155 Hz.

**Spike 3, swap and step-FX: the swap holds, the comb formula was wrong.**
- 110,201 published phrases, with 200 pauses of 500 each, most of them mid-crossfade: no data races, bad reads or leaks. Freeing at once, on purpose, was caught.
- The peak is **4** phrases while a new one is being built, and 3 after each sweep. Budget memory for 4. Use `seq_cst` loads and stores, not a separate fence, because ThreadSanitizer cannot check fences.
- **The comb delay in section 4.2 rings sharp**: 108 cents at 55 Hz, 15 at 440 Hz, and 202 for the hollow version at 55 Hz. It leaves out the 25 Hz DC blocker inside the loop. `Comb.new` solves for the delay with both filters and the decay, and is within 1 cent from 55 to 1760 Hz, both versions, at 48 and 96 kHz.
- Jawari and comb stay finite and bounded at +24 dBFS and settle afterwards. Both pass `@budget(max_heap_allocs: 0)`. The jawari spike leaves out the high-shelf bloom.

### 5.2 Corrections from real samples (Milestone 1, 31 Dec 2026)

Tuned and scored on about 900 labelled samples that ship with GarageBand and Logic (`engine/tools/score_apple.py`), so these numbers are not from unseen data. **This section wins over section 3.** Of 392 named notes: 313 right, 27 an octave out (some are layered sounds), 5 wrong, 47 left unpitched, mostly very low or very short. "Right" means within 0.6 of a semitone, taking middle C as either C3 or C4 because the libraries disagree, so some octave errors may be hidden.

- **Onset floor is 0.3, not 0.05.** At 0.05, 254 of 412 single notes were heard as two or more hits; at 0.3 it is 65, and the two busiest drum loops looked at kept every hit.
- **Peak threshold:** `flux > 0.15 + 1.5 * local median` over 21 frames. The doc left this open.
- **Pitch is read at 12 kHz, then refined at 48 kHz.** The clarity used is the lower of the two, because a snare with its top removed looks like a clean note.
- **Readings start where the attack reaches 80%,** not at the peak. A swelling note peaks at its very end and left nothing to read.
- **A single reading an exact octave out is folded back** before the spread is measured. It was refusing good notes.
- **Kick or bass is decided by pitch fall, not length.** The 130 ms rule called 45 of 48 bass loops kicks. Low sounds with a steady note above 140 Hz go on down the tree.
- **Four or more hits are cut at the hits,** even in a level loop. One long hit that dies away, such as a bell, stays whole instead of being cut at random.
- **A loop's role is a vote** over up to eight of its hits, and its descriptor is the loudest hit of the winning role.
- Known weak spots: 16 of 42 bass loops still come out as kick, so they won't be tuned. Some deep electronic kicks come out as bass. Notes under 28 Hz are never read. The cache keeps entries for files that changed or went away, so M4 should drop them. Hit detection holds about 100 KB per second of sound, which relies on the decoder's 30 s cap.

### 5.3 What Milestone 3 changed (31 Dec 2026)

Where this differs from sections 1 and 2, this wins.

- **Phase from loudness works.** Rebuilding phases with the section 1.2 method and measuring the loudness again comes back within about 1.4% on a plucked note. The formulas there are right as written for zero-phase frames.
- **Morph adds loudness straight, not in quadrature.** The hills carry no phase at that point, so nothing can cancel, and only a straight sum gives back A exactly at the start and B exactly at the end. It lasts as long as the longer sound, because it has to end on B.
- **Intersect keeps each partial's own shape.** Using the widened copies as the result (section 1.5) flattens each peak, and the phase step then hears several pitches in one: a shared 500 Hz tone came out at a tenth of its level. The widened copies now only decide how much of the real shape stays.
- **Intersect moves A onto B's note first** when both have a pitch, at most half an octave.
- **Loudness.** Results are levelled to a peak of 1, by at most 24 dB. A pad crossed with a hi-hat has nothing in common and gives no sound, and that blend is left out.
- **Cross measures B's floor against its loudest moment,** not against each frame. Section 1.3's version lifted the hiss left after B had died away.
- **Ghost uses the middle loudness over time** of each bin in place of the flux gate and the two median filters of section 2.2. An attack lasts a frame or two, so it is never the middle value. One 8192 FFT size does both jobs.
- **The ghost loop is a fixed 262144 frames** (5.5 s) and not a number of bars. It has no beat, so a tempo change never has to make it again. Exports fade its end into its start over 100 ms.
- **Cost:** about 0.2 s for a new phrase from real samples with all three blends and the ghost, on the worker.

---

## 6. Key Citations
- **Laroche, J., & Dolson, M. (1999).** *Improved Phase Vocoder Time-Scale Modification of Audio.* IEEE Trans. SAP 7(3).
- **Průša, Z., Balazs, P., & Søndergaard, P. L. (2017).** *A Noniterative Method for Reconstruction of Phase from STFT Magnitude.* IEEE/ACM Trans. ASLP 25(5); **Průša & Holighaus (2017)**, *Phase Vocoder Done Right*, EUSIPCO.
- **Imai, S., & Abe, Y. (1979)** & **Röbel, A., & Rodet, X. (2005).** *Efficient Spectral Envelope Estimation (True Envelope).* DAFx-05.
- **Henderson, T., & Solomon, J. (2019).** *Audio Transport: A Generalized Portamento via Optimal Transport.* DAFx-19.
- **Paul, N. O. (2006).** *PaulStretch* random-phase OLA; **Griffin, D. W., & Lim, J. S. (1984)** (Power-COLA); **FitzGerald, D. (2010)** (HPSS median filtering, DAFx-10); **Driedger, J. et al. (2014)** (HPSS margin, ISMIR); **Glasberg & Moore (1990)** (ERB bandwidth).
- **Böck, S., & Widmer, G. (2013).** *Maximum Filter Vibrato Suppression for Onset Detection (SuperFlux).* DAFx-13; **de Cheveigné & Kawahara (2002)** (YIN); **Peeters (2004)** (CUIDADO audio descriptors).
