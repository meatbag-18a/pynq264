# Phase 6b results

## Step 3: old-core cycle profile (A1)

Where the old hardh264 intra core (`rtl/h264/h264_intra_core.v` around the
`vendor/hardh264` fork) spends its ~825–930 CLK2 per macroblock, stage by
stage. This is the input for the new core's cycle budget (`docs/h264-core.md`,
A2).

### Method

- GHDL behavioural bench `sim/hardh264/h264enc_tb.vhd`, `FEEDDELAY=0` (as
  `run.py`), one frame. The VCD holds only the ~50 handshake and FSM
  signals needed.
- Analysis with `sim/hardh264/stage_profile.py` (how to run it:
  `sim/hardh264/README.md`).
- The luma predictor `h264intra4x4` paces the whole core, so every CLK2 of
  the frame is put into one class of its FSM. A waiting cycle with several
  causes at once goes to the cause that clears last in that wait episode,
  so each class is roughly what removing that cause alone would save.
- Content: 320×32 strips (20 MBs/row, 2 rows, 40 MBs) cropped from frame 0
  of the corpus clips at (800, 524).
  - The machine was shared with place-and-route, so frames had to stay small.
  - The row-end drain is a fixed cost per row: it is measured per row
    boundary and projected to 1080p (120 MBs/row, 67 row boundaries).
  - The first MB row has no top neighbours. Its timing is the same as
    other rows; only the bits differ.

### Totals

| Clip (320×32 strip) | QP | bits/MB | CLK2/MB (frame) | CLK2/MB w/o row/frame-end drain | Row-end drain, CLK2 per row | Projected 1080p CLK2/MB |
|---|---:|---:|---:|---:|---:|---:|
| CSGO | 28 | 161 | 867 | 843 | 445 | 847 |
| crowd_run | 24 | 312 | 868 | 843 | 455 | 847 |
| old_town_cross | 28 | 329 | 867 | 843 | 445 | 847 |
| crowd_run | 12 | 1,044 | 922 | 876 | 821 | 883 |
| crowd_run | 4 | 1,690 | 1,240 | 1,173 | 1,257 | 1,184 |

- **The pure pipeline costs exactly 843 CLK2/MB**, independent of content
  and QP up to a few hundred bits/MB. The MB period at the predictor is a
  constant 843 (p95 = median).
- Above that, CAVLC/tobytes back-pressure adds cycles:
  - at 1,044 bits/MB, +33 CLK2/MB, in bursts (MB period p95 1,130,
    max 1,658);
  - at 1,690 bits/MB, +330 CLK2/MB.

### Per stage: the luma predictor's cycles (CLK2/MB)

| Class (h264intra4x4 FSM) | CSGO q28 | town q28 | crowd q12 | crowd q4 |
|---|---:|---:|---:|---:|
| **wait: own feedback (the I4x4 loop)** | 582.0 | 582.0 | 577.5 | 564.8 |
| predict: SAD + mode decision (states 3–11) | 144.0 | 144.0 | 144.0 | 144.0 |
| predict: residual out (states 12–15) | 64.0 | 64.0 | 64.0 | 64.0 |
| predict: block tail (states 16–19) | 36.0 | 36.0 | 36.0 | 36.0 |
| predict: MB / top load (states 0–2, 20) | 11.0 | 11.0 | 11.0 | 11.0 |
| wait: xbuffer full (CAVLC back-pressure) | 5.7 | 0 | 43.4 | 352.9 |
| wait: input (feeder) | 0.6 | 0 | 0.6 | 0.6 |
| row-end drain (here: 20 MBs/row) | 11.1 | 11.1 | 20.5 | 31.4 |
| frame-end drain | 12.6 | 12.6 | 25.4 | 35.5 |
| **total** | **867** | **867** | **922** | **1,240** |

- The predictor works for only 255 CLK2/MB (16 blocks × ~16 states). It
  spends **~580 CLK2/MB (67 %) waiting for the reconstruction of its own
  previous block**.
- The chroma predictor (`h264intra8x8cc`) is never on the critical path:
  - it waits for CHREADY (luma lets it into the shared coretransform) or
    for its own feedback;
  - its 8 blocks enter coretransform while luma block N is still in
    quantise/inverse, i.e. in the shadow of the luma loop.
- **Wait: coretransform busy** (luma or chroma) never shows up as a
  separate cause: the feedback always clears later.

### Per stage: unit occupancy (CLK2/MB, crowd q12 / crowd q4)

| Unit | q12 | q4 | Note |
|---|---:|---:|---|
| coretransform busy (4 rows in + 16 serial coefficients out) | 552 | 552 | 24 blocks × 23; 1 coeff/CLK2 |
| coretransform / quantise / dequantise VALID | 384 / 392 / 384 | same | 24 blocks × 16 coeffs (+ 8 chroma DC in quantise) |
| chroma DC (dctransform VALID) | 8 | 8 | |
| invtransform rows / recon feedback rows | 96 / 96 | same | 24 blocks × 4 rows |
| cavlc reading (ENABLE, 1 coeff/CLK2) | 384 | 384 | content independent |
| cavlc encoding (state ≠ IDLE) | 502 | 739 | ~4.4 bits per CLK (= 2.2 per CLK2) |
| tobytes packing (ptr ≠ 0) | 715 | 1,128 | **~1.5 bits/CLK2 (~3 bits per CLK)** |
| tobytes READY = 0 (FIFO ≥ 24 tokens) | 193 | 527 | |
| xbuffer READYI = 0 (full) | 72 | 389 | stalls the luma predictor at state 11 |
| header VALID | 9 | 9 | |

For the flat clips: cavlc encoding 191–248 CLK2/MB; tobytes 135–251;
xbuffer full 34; tobytes READY = 0 ≤ 4.

### The I4x4 loop

The loop is timed per pair of consecutive 4×4 luma blocks N, N+1, from the
first residual row of N out of the predictor to the first residual row of
N+1. Medians are in CLK2; the steps add up to the period. They are the same
on every clip; the means only grow under back-pressure.

| Step | CLK2 |
|---|---:|
| 4 residual rows out of the predictor (row 1 → row 4) | 3 |
| → first coefficient out of coretransform (row/column butterflies) | 5 |
| → 16th coefficient (**serial, 1 coeff/CLK2**) | 15 |
| → 16th dequantised coefficient (quantise + dequantise latency) | 7 |
| → first inverse row (inverse transform, needs the whole block) | 7 |
| → 4th inverse row (serial rows) | 3 |
| → last reconstructed row fed back (recon) | 2 |
| → N+1's first residual row: odd N (N+1's SAD already done) | 5 |
| → N+1's first residual row: even N (SAD + mode decision run only now) | 14 |
| **Block period: odd N / even N / MB boundary** | **47 / 56 / 66** |

- Per MB: 8 × 56 + 7 × 47 + 66 = **843 CLK2**, which is exactly the
  measured MB period.
- **Loop latency** (last residual row of N in → first residual row of N+1
  out) is **44 CLK2** for odd N and **53 CLK2** for even N.
  - About 21 of these cycles are serialisation: 3 + 15 + 3, from the
    1-coefficient-per-CLK2 datapath.
  - About 26–35 are pipeline latency: transform 5, quantise/dequantise 7,
    inverse transform 7, recon 2, and predictor restart 5–14.
- Even N: block N+1 is N's right neighbour. The predictor waits in state 19
  for N's feedback, then runs its 9-state SAD/mode decision on the new left
  column. That puts the mode decision inside the loop: +9 CLK2 per pair.
- Odd N: with V/H/DC (all this core does) N+1 uses none of N's pixels, so
  its SAD overlaps the loop. Its output still waits for N's feedback (state
  11), so the dependency is enforced even though it isn't needed.
  - With all 9 I4x4 modes some odd→even pairs do depend on N (e.g. block
    2's top-right is block 1).

### Row-end drain

- 445 CLK2 per row boundary for flat content, 821 at 1,044 bits/MB and
  1,257 at 1,690 bits/MB. That is **3.7–10.5 CLK2/MB at 1080p (0.4–0.9 %)**.
- It is not the ~4.5 % estimated in Phase 6. The bench's `rowdrain_clk2`
  counts the feeder's whole wait for `XBUFFER_DONE`, including the last
  MB's own ~843 CLK2 of processing. On top of that, CIF has only 22
  MBs/row.
- The drain is real but small at 1080p. The new core should still not
  drain at row ends (the NEWLINE rule), because it does cost ~2–5 % in
  narrow test frames.

### Implications for the new 4-wide, one-clock core

Budget: 408 cycles/MB at 100 MHz, target ≤ 370.

1. **The I4x4 loop is the whole problem.**
   - In the old core, 16 blocks × (3 + 44…53) CLK2 make up the 843.
   - The new budget is 16 × (4 + L) plus chroma and MB overhead.
     - If the 8 chroma blocks (32 row slots) are hidden in loop bubbles,
       as the old core already does: 16 × (4 + L) + ~10 ≤ 370 gives
       **L ≤ 18 cycles**.
     - If chroma is not hidden: 16 × (4 + L) + 32 + ~10 ≤ 370 gives
       **L ≤ 16**.
   - The old core's L of 44–53 CLK2 is ~21 serialisation (gone with a
     4-wide datapath) plus **26–35 pipeline latency**.
   - So the forward transform, quantise, dequantise, inverse transform,
     recon and next-block prediction together need about **half the old
     pipeline depth**. Rough split: transform 2–3, quantise 2,
     dequantise 1–2, inverse 3–4, recon 1, prediction/residual 2–3 cycles,
     so that L ≈ 14–16.
2. **Keep the mode decision out of the loop.**
   - The old core's dependent pairs pay +9 CLK2 for running the SAD after
     the feedback arrives.
   - With all 9 modes, the left/top-right-dependent modes of N+1 need N's
     reconstruction.
   - Options:
     - decide on source pixels (only the residual/prediction uses the
       reconstruction);
     - or evaluate the independent modes during the loop and only the
       dependent ones after it, in ≤ 2 cycles.
   - Don't enforce dependencies that aren't there: the odd→even V/H/DC
     waits above.
3. **CAVLC and tobytes cannot be reused at their current widths in a
   370-cycle MB.**
   - CAVLC reads **1 coefficient per cycle: 392 cycles/MB for any
     content** (384 AC/luma + 8 chroma DC). That is already above 370 at
     one clock.
     - It needs ≥ 2 coefficients per cycle on input, skipping of all-zero
       blocks (coded_block_pattern), or a luma/chroma pair of CAVLCs
       (already anticipated in the phase file).
   - tobytes packs ~3 bits per its clock (~1.5 per CLK2; tokens are taken
     4 bits at a time with per-token remainder losses). At one 100 MHz
     clock, 1,100 bits/MB alone would take **~370 cycles**: right at the
     target.
     - A token-per-cycle packer (barrel shifter, ≥ 8 bits/cycle on
       average) is needed for margin.
   - CAVLC encoding itself (~4.4 bits per CLK) gives ~250 cycles at
     1,100 bits/MB at one clock: fine if fed fast enough.
4. **Back-pressure today.**
   - Up to ~300 bits/MB: none.
   - At 1,044 bits/MB: +33 CLK2/MB mean, but bursty (p95 MB 1,130).
   - At 1,690 bits/MB: +330 (tobytes busy 91 % of the frame).
   - The new core's bitstream side needs a buffer of ≥ 1 MB between the
     loop and CAVLC so that bursts of dense MBs are averaged. xbuffer holds
     about 1 MB today.
5. **Row-end drain is < 1 % at 1080p.** Avoiding it is still right but not
   a priority.

Old-core Fmax ~116 MHz at CLK2 (Phase 6). With 847 CLK2/MB that is ~137k
MB/s ≈ 16.8 fps at 1080p, consistent with the Phase 6 finding that a
single old core needs CLK2 ≈ 210 MHz for 1080p30.

## Step 3: architecture cycle model (A3)

Checks the cycle budget of the proposed core ([../h264-core.md](../h264-core.md))
before any RTL: `sim/h264/cycle_model.py` (usage: `sim/h264/README.md`).

### Method

- Transaction-level model: S1 analysis as an MB-serial server; S2
  transform loop as a block-level list scheduler (one 4-sample row issued
  per cycle, true intra dependencies with loop latency L, I16/chroma DC
  paths, cross-MB dependencies of intra MBs); a coefficient buffer of D MB
  slots; S3 bitstream token by token (each CAVLC word with its real
  length, a FIFO to the packer, valid/ready stalls).
- Input: per-MB statistics parsed from real streams by
  `sim/h264/mbstats.py` (MB bits, header bits, the length of every CAVLC
  syntax element of every block): frame 0 of the 40 `*_6b` corpus runs and
  the five A1 strips. The parser is self-checking (every slice must be
  consumed exactly to its trailing bits; 8,160 MBs). P and I16 MBs are
  synthesised from the same residual blocks with their own header sizes.
- The old core's configuration (CLK2: A1's block periods 47/56/66, xbuffer
  rules, h264cavlc 1 coeff/CLK2 + 3 banks + one word per CLK, h264tobytes
  ⌈VL/4⌉ CLK per word with READY below 24 words, NEWLINE row-end drain)
  runs through the same machinery as validation.

### Validation (old core)

| Data | Measured | Model |
|---|---|---|
| A1 strips, CLK2/MB (crowd q4 / q12 / q24, town q28, CSGO q28) | 1,240 / 922 / 868 / 867 / 867 | 1,241 / 924 / 866 / 865 / 865 |
| A1 crowd q12, per-MB period, mean abs difference (not at row ends) | — | 3.6 CLK2 (q4: 21) |
| Pure pipeline (flat content) | 843 | 844 |
| 1080p corpus, 40 points, whole frame 0 vs Verilator (10 frames) | 847–1,326 CLK2/MB | mean abs error **0.2 %**, max 1.3 % |

So the bitstream-side mechanics (word counts and lengths, FIFO and READY
thresholds, back-pressure on the loop) are modelled correctly: the strips
with A1's back-pressure (+33 and +330 CLK2/MB over the pure pipeline at
1,044 and 1,690 bits/MB) match within 2 CLK2/MB in total.

### New core: cycle budget per MB type (100 MHz, L = 14, wavefront, 4 coefficient slots)

| MB type | slice | bits/MB | S1 analysis | S2 loop alone | S3 bitstream alone | cycles/MB (pipeline, steady) | p95 MB period | margin to 370 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| I4 | I | 46 | 74 | 124 | 1 | 124 | 124 | +246 |
| I4 | I | 304 | 74 | 124 | 116 | 124 | 167 | +246 |
| I4 | I | 704 | 74 | 124 | 168 | 168 | 184 | +202 |
| I4 | I | 1100 | 74 | 124 | 242 | 242 | 266 | +128 |
| I4 | I | 1702 | 74 | 124 | 357 | 357 | 376 | +13 |
| I16 | I | 34 | 74 | 102 | 4 | 102 | 102 | +268 |
| I16 | I | 304 | 74 | 102 | 117 | 117 | 149 | +253 |
| I16 | I | 706 | 74 | 102 | 175 | 175 | 196 | +195 |
| I16 | I | 1100 | 74 | 102 | 250 | 250 | 275 | +120 |
| I16 | I | 1698 | 74 | 102 | 368 | 368 | 390 | +2 |
| P | P | 40 | 168 | 96 | 1 | 168 | 168 | +202 |
| P | P | 275 | 168 | 96 | 116 | 168 | 222 | +202 |
| P | P | 667 | 168 | 96 | 167 | 168 | 187 | +202 |
| P | P | 1070 | 168 | 96 | 240 | 240 | 267 | +130 |
| P | P | 1668 | 168 | 96 | 356 | 356 | 376 | +14 |
| S | P | 0 | 168 | 96 | 0 | 168 | 168 | +202 |

- **≤ 370 holds up to 1,100 bits/MB for every MB type, with ≥ 120 cycles
  (~33 %) margin** (worst: I16x16 at 250 cycles/MB). It still holds at
  ~1,700 bits/MB (357–368).
- I frames are bitstream-bound above ~400 bits/MB; P frames are
  analysis-bound (S1: 168 cycles with even MVs, 232 with 24 refinement
  points) up to ~700 bits/MB.

### Findings

1. **Wavefront issue order removes the I4x4 loop problem.** At L = 14 the
   I4x4 MB takes 124 cycles in wavefront order vs 174 in z-order and 265
   fully serial; L = 30 still gives 217. The 8 chroma blocks fit in the
   bubbles.
2. **The bitstream side is word-bound, not bit-bound**: at low QP a CAVLC
   word carries ~5 bits, so 1,100 bits/MB ≈ 215 words/MB. Cycles/MB at
   1,100 bits/MB (every MB that dense): new CAVLC (4 coefficients in, one
   word per cycle) + word-per-cycle packer **241**; with 2 levels/cycle
   155; 2 × h264cavlc + new packer 390; 1 × h264cavlc 434;
   2 × h264cavlc + h264tobytes 402; new CAVLC + h264tobytes 362.
   **Neither h264cavlc nor h264tobytes can be reused at one clock.**
3. Coefficient buffer: 4 MB slots suffice (2 slots cost ≤ 2 %, 8 gain
   ≤ 2 %).
4. Real I-frame sequences (whole frame 0, corpus): every frame up to 1,100 bits/MB averages ≤ 252 cycles/MB, worst MB row ≤ 272 (film crowd_run QP 16, 959 bits/MB); QP 12 crowd_run (1,256 bits/MB) 258 / 317; only syn_noisy QP 12 (1,971 bits/MB) is above 370 (386). Table: [../h264-core.md](../h264-core.md) §3.5.
5. **Input side:** with PLAN.md's 16-line double buffer, a 1080p60 source
   (every second frame encoded) forces 197 cycles/MB while the encoded
   frame arrives; I frames above ~850 bits/MB and most P frames exceed
   that. Open decision D8 in the architecture document (raster → MB
   through DDR).

## Step 3: decisions applied; 1080p60 check

The user's decisions on [../h264-core.md](../h264-core.md) (§8, D1–D12,
2026-12-11) are applied to the document, PLAN.md and the phase files. Two
change the model: **K = 2** levels per cycle in the new CAVLC (D11, now
the model's default; `-K 1` for the old numbers) and the **input frame in
DDR** (D8), which removes the source-line-rate limit and lets the core
average over a frame or a GOP. Runs: `cycle_model.py --section
budget|sweep|pframes|p60`, plus one `--section corpus --rows 0`; max RSS
≤ 50 MB.

### Budget per MB type at K = 2 (100 MHz, L = 14, wavefront, 4 coefficient slots)

| MB type | slice | bits/MB | S1 analysis | S2 loop alone | S3 bitstream alone | cycles/MB (pipeline, steady) | p95 MB period | margin to 370 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| I4 | I | 46 | 74 | 124 | 1 | 124 | 124 | +246 |
| I4 | I | 304 | 74 | 124 | 110 | 124 | 178 | +246 |
| I4 | I | 704 | 74 | 124 | 146 | 146 | 154 | +224 |
| I4 | I | 1100 | 74 | 124 | 156 | 156 | 160 | +214 |
| I4 | I | 1702 | 74 | 124 | 174 | 174 | 181 | +196 |
| I16 | I | 34 | 74 | 102 | 4 | 102 | 102 | +268 |
| I16 | I | 304 | 74 | 102 | 111 | 111 | 146 | +259 |
| I16 | I | 706 | 74 | 102 | 149 | 149 | 160 | +221 |
| I16 | I | 1100 | 74 | 102 | 161 | 161 | 165 | +209 |
| I16 | I | 1698 | 74 | 102 | 179 | 179 | 187 | +191 |
| P | P | 40 | 168 | 96 | 1 | 168 | 168 | +202 |
| P | P | 275 | 168 | 96 | 110 | 168 | 230 | +202 |
| P | P | 667 | 168 | 96 | 145 | 168 | 214 | +202 |
| P | P | 1070 | 168 | 96 | 155 | 168 | 176 | +202 |
| P | P | 1668 | 168 | 96 | 173 | 173 | 180 | +197 |
| S | P | 0 | 168 | 96 | 0 | 168 | 168 | +202 |

- **Worst MB type at 1,100 bits/MB: 168 cycles (P, S1-bound), margin ≈
  200 to 370** (K = 1: I16 at 250). I4/I16 at 1,700 bits/MB: 174 / 179.
- Bitstream path at 1,100 / 1,700 bits/MB: 155 / 174 cycles (K = 1: 241 /
  356; K = 4: 152 / 156).
- Whole-frame corpus I frames (frame 0, 40 points): ≤ 186 cycles/MB, worst
  MB row ≤ 188, including syn_noisy QP 12 at 1,971 bits/MB (K = 1: 386).
- Synthetic P frames: 168 cycles/MB with 8 refinement points, 232 with 24,
  at every mix up to ~1,000 bits/MB: S1 sets the pace.

### 1080p60 GOP check (`--section p60`)

One core at 100 MHz, 1080p60: **204 cycles/MB**; 240 Mb/s CBR → 490
bits/MB on average; GOP = 1 I + 9 P, I frame at r × the P-frame bits.
Frame cycles = steady cycles/MB × 8,160 + 2,000; *T* = 1/60 s. *Input
lag*: how far the core falls behind the source with the input frame in
DDR (input frame buffers needed = 1 + ⌈lag⌉).

| r (I/P bits) | I bits/MB | P bits/MB | ME refinement points | P mix | I cycles/MB | P cycles/MB | I frame / T | P frame / T | GOP / 10 T | input lag (frames) | input frame buffers |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 3 | 1225 | 376 | 8 | film, high motion | 158 | 168 | 0.78 | 0.82 | 0.82 | 0.00 | 1 |
| 3 | 1225 | 383 | 8 | all P_16x16 | 158 | 168 | 0.78 | 0.82 | 0.82 | 0.00 | 1 |
| 3 | 1225 | 394 | 24 | film, high motion | 158 | 232 | 0.78 | 1.14 | 1.10 | grows | - |
| 3 | 1225 | 378 | 24 | all P_16x16 | 158 | 232 | 0.78 | 1.14 | 1.10 | grows | - |
| 4 | 1508 | 358 | 8 | film, high motion | 166 | 169 | 0.81 | 0.83 | 0.83 | 0.00 | 1 |
| 4 | 1508 | 348 | 8 | all P_16x16 | 166 | 168 | 0.81 | 0.82 | 0.82 | 0.00 | 1 |
| 4 | 1508 | 366 | 24 | film, high motion | 166 | 232 | 0.81 | 1.14 | 1.10 | grows | - |
| 4 | 1508 | 356 | 24 | all P_16x16 | 166 | 232 | 0.81 | 1.14 | 1.10 | grows | - |
| 5 | 1751 | 329 | 8 | film, high motion | 174 | 168 | 0.86 | 0.82 | 0.83 | 0.00 | 1 |
| 5 | 1751 | 327 | 8 | all P_16x16 | 174 | 168 | 0.86 | 0.82 | 0.83 | 0.00 | 1 |
| 5 | 1751 | 342 | 24 | film, high motion | 174 | 232 | 0.86 | 1.14 | 1.11 | grows | - |
| 5 | 1751 | 334 | 24 | all P_16x16 | 174 | 232 | 0.86 | 1.14 | 1.11 | grows | - |

For comparison, K = 1 (8 refinement points, film mix):

| r (I/P bits) | I bits/MB | P bits/MB | ME refinement points | P mix | I cycles/MB | P cycles/MB | I frame / T | P frame / T | GOP / 10 T | input lag (frames) | input frame buffers |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 3 | 1225 | 376 | 8 | film, high motion | 264 | 168 | 1.29 | 0.82 | 0.87 | 0.29 | 2 |
| 4 | 1508 | 358 | 8 | film, high motion | 317 | 169 | 1.55 | 0.83 | 0.90 | 0.55 | 2 |
| 5 | 1751 | 329 | 8 | film, high motion | 357 | 168 | 1.75 | 0.82 | 0.92 | 0.75 | 2 |

DDR at 1080p60 (MB-tiled, 384 B/MB): input write + read 376 MB/s, recon
write + reference read 376 MB/s, NAL 30 MB/s, total ~0.78 GB/s.

### Findings

1. **One core plausibly does 1080p60 with 8 ME refinement points**: every
   frame at 0.78–0.86 T (I 158–174, P 168 cycles/MB), ~15 % margin, no
   GOP averaging needed. Phase 11's two engines stay the plan of record
   until this is measured; the finding is noted in its phase file.
2. **24 refinement points do not fit at 60 fps** (S1 232 > 204: GOP at
   1.10 T, the lag grows whatever the buffering). They would need S1 ≤
   ~190 (overlap the MC fetch with the next MB's intra costs, or a second
   SAD unit).
3. **K = 2 is what makes 60 fps I frames fit.** At K = 1 the I frame
   takes 1.29–1.75 T; the GOP still fits (0.87–0.92 T) only with a second
   DDR input frame buffer (lag ≤ 0.75 frame).
4. A P_Skip bypass of S2 (D12) would not help: S1, not S2, limits P
   frames. Loop latency should stay ≤ ~22 (L = 30: 217 cycles/MB on dense
   I frames).

## R1b: S3 throughput at high bit rates

R1's S3 was measured only up to ~600 bits/MB. R1b measures it on
realistic high-rate content and cuts its words. Bench `COCOTB_TEST_FILTER=highrate
sim/h264/run.py s3`: 8×4-MB I pictures coded by the S1/S2 reference
models (`intra.encode_frame` + `xform`, I4x4 decisions) on synthetic
*noisy* (dense small levels: the worst words per bit) and *mixed*
(structured, larger levels) content. No record gaps and `nal_ready` = 1.
Every slice NAL is byte-exact against `models/bitstream.py`. Cycles/MB
are counted from `start` to `nal_last` over 32 MBs, so they include
about 4 cycles/MB of slice framing (header and drain).

### Where R1's cycles went

R1 measured: packer words per MB by source, and CAVLC words by type.
mbstats' parse of the same pictures through `tokens_r1` gives the same
counts.

| content | QP | bits/MB | cycles/MB | MB header | coeff_token | levels | total_zeros/runs | packer words | CAVLC busy, no word | feeder empty |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| noisy | 32 | 667 | 136.8 | 8.0 | 25.6 | 46.5 | 19.3 | 99.8 | 31.3 | 2.7 |
| noisy | 26 | 1,085 | 152.1 | 8.0 | 26.0 | 76.8 | 24.1 | 135.2 | 13.9 | 0.0 |
| noisy | 18 | 1,752 | **201.4** | 8.0 | 25.9 | 141.9 | 21.4 | 197.6 | 0.8 | 0.0 |
| noisy | 14 | 1,996 | **220.3** | 8.0 | 26.0 | 162.8 | 19.8 | 216.9 | 0.3 | 0.0 |
| mixed | 20 | 1,095 | 152.0 | 8.0 | 25.8 | 73.9 | 16.0 | 124.0 | 22.2 | 2.8 |
| mixed | 15 | 1,380 | 154.4 | 8.0 | 25.8 | 83.2 | 18.2 | 135.5 | 14.9 | 0.8 |
| mixed | 11 | 1,651 | 169.4 | 7.9 | 26.0 | 106.3 | 18.2 | 158.7 | 7.4 | 0.2 |
| mixed | 8 | 1,961 | 181.5 | 8.0 | 26.0 | 121.2 | 17.5 | 173.1 | 5.2 | 0.1 |

- **Above ~1,100 bits/MB, S3 is bound by packer words: one word per
  cycle, and the packer is never the stall** (packer-not-ready cycles
  ≤ 0.2/MB). A coded block costs 1 coeff_token word, ceil(levels/2)
  level words and a run word, so ~45 of the words per MB carry only
  coeff_token or run bits. The MB header is 8 words per I4x4 MB.
- At 1,752 bits/MB (the 60p I-frame rate) R1 needs 201 cycles/MB:
  over the ~190 target and at the 204 budget. 30p is fine: ≤ 152
  cycles/MB up to 1,100 bits/MB.
- Below ~1,100 bits/MB the CAVLC input is the limit. With a 4-row
  feeder FIFO and a ~5-cycle BRAM read loop, a block takes ~5 cycles
  instead of 4.

### Changes

The task's preference order was considered first:

1. **A word combiner in front of the packer cannot help.** Its input
   is the arbiter's one word per cycle, and the CAVLC issues one token
   per cycle. Merging words after that point leaves the cycle count
   unchanged. A 2-word-wide arbiter/combiner would only absorb the
   header bursts: the CAVLC's ~170 tokens/MB at 1,752 bits/MB remain.
2. **Merging in the CAVLC (done, `h264_cavlc.v`).** A block is now
   max(1, ceil(levels/2)) tokens. coeff_token + T1 signs ride on the
   first token and the run piece (total_zeros + run_befores, from the
   walker) on the last. In S, a token's coeff_token/level pieces are
   grouped greedily into ≤ 3 words of ≤ 32 bits; the grouping is
   computed from the V registers. The run piece is appended to the last
   word if the total is ≤ 32 bits, else it goes out as one more word.
   Valid/ready and the FIFOs are unchanged. The P state machine loses
   its CT/RUN-only states.
3. **Feeder FIFO 4 → 8 rows (`h264_coef_feed.v`).** This covers the
   read loop, so the CAVLC gets one row per cycle (4 cycles per 4x4
   block).
4. MB-writer lookahead and header merging were not needed (see below).

### Result (R1b RTL, same pictures)

| content | QP | bits/MB | cycles/MB R1 | cycles/MB R1b | MB header words | CAVLC words | CAVLC tokens | packer words | CAVLC busy, no word | feeder empty |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| noisy | 32 | 667 | 136.8 | 110.9 | 8.0 | 60.1 | 59.6 | 68.4 | 30.6 | 8.8 |
| noisy | 26 | 1,085 | 152.1 | 122.6 | 8.0 | 81.2 | 80.5 | 89.5 | 28.6 | 1.5 |
| noisy | 18 | 1,752 | 201.4 | **160.0** | 8.0 | 144.2 | 141.1 | 152.5 | 4.4 | 0.0 |
| noisy | 14 | 1,996 | 220.3 | **177.7** | 8.0 | 165.2 | 160.8 | 173.5 | 1.1 | 0.0 |
| mixed | 20 | 1,095 | 152.0 | 126.2 | 8.0 | 85.3 | 83.6 | 93.7 | 23.6 | 5.9 |
| mixed | 15 | 1,380 | 154.4 | 127.8 | 8.0 | 93.6 | 87.5 | 101.9 | 19.3 | 3.2 |
| mixed | 11 | 1,651 | 169.4 | 141.6 | 7.9 | 114.7 | 106.5 | 122.8 | 14.4 | 1.3 |
| mixed | 8 | 1,961 | 181.5 | 155.7 | 8.0 | 132.3 | 118.8 | 140.6 | 10.3 | 1.4 |

- CAVLC words per MB drop by ~45 (−25 to −45 %). **1,752 bits/MB: 201 →
  160 cycles/MB; 1,996: 220 → 178.** Up to 1,100 bits/MB: ≤ 126 (the
  CAVLC input bound: ~26 blocks × 4 cycles + header).
- At high rates S3 is still bound by words, now ≈ the K = 2 level-pair
  limit plus the 8 header words. Small levels also cost bits: per bit,
  noisy content has more levels than any corpus stream, so it is the
  worst case here.
- Packer stalls are ≤ 0.3/MB and MB-header stalls are 0. The 4–14
  cycles/MB of "CAVLC busy, no word" on mixed content at ≥ 1,380
  bits/MB come from MB hand-over and multi-word escape tokens, where S
  takes 2–3 cycles per token. The remaining cut is MB-writer lookahead
  (≤ ~10 cycles/MB). It is not needed for the targets.

Cost (yosys `synth_xilinx -flatten`, module alone): `h264_cavlc` 2,218
→ 2,541 LUT (**+323**), 1,540 → 1,575 FF, 14 RAM32M unchanged. The
increase is the grouping shifters and the run-append shifter.
`h264_coef_feed` 19 → 24 LUT (+5), 29 → 33 FF; the 8-entry FIFO still
fits the same RAM32M. D9: the grouping logic sits between the V and S
registers (length adds, compares, ≤ 32-bit shifts). The run append is
on the S → FIFO path: a LUTRAM read, a 6-bit add/compare and a 32-bit
shift. No P&R was run.

Benches: `run.py s3` (streams under back-pressure, throughput,
highrate) passes, with every slice NAL byte-exact and all checkers 0.
`run.py cavlc` passes. Broken variants, all caught:

| variant | bench | result |
|---|---|---|
| `h264_cavlc` BUG=3: a multi-word token skips a word when the output FIFO is full | `run_variant.py cavlc BUG=3`; `s3 CAVLC_BUG=3` (streams) | random + corners fail; s3: NAL differs (random0, under back-pressure) |
| `h264_cavlc` BUG=4: run piece always appended (merge past 32 bits) | `cavlc BUG=4`; `s3 CAVLC_BUG=4` | out_len 33/34 asserted; s3: NAL differs |
| `h264_cavlc` BUG=2 (R1's, now: a token carrying coeff_token dropped under a full FIFO) | `cavlc BUG=2` | random + corners fail |
| `h264_coef_feed` BUG=1: room for 9 rows (FIFO overrun when the CAVLC stalls) | `s3 FEED_BUG=1` | NAL differs |

`h264_cavlc` and `h264_coef_feed` gained a `sim_n_err` output (the sum
of their checkers; 0 without `SIM`) for the core's `sim_n_err`.

### Cycle model updated to the RTL's word scheme

`cycle_model.py` now models S3 as built. The `--scheme` options are r1b
(the default), r1, and greedy (A3's old assumption). Each block's words
follow `tokens_r1`, from the real CAVLC rules. The MB header uses one
word per syntax element (`header_words_r1`: 8 for I4x4, 4 for I16x16,
6–7 for P_L0_16x16 in a P slice). The CAVLC stages L → A → C are
modelled as in the RTL: 4 cycles per 4x4 block in (5 with R1's feeder),
a2c after the previous block's last token and its run walker, 6 cycles
from token to output FIFO, and 9 words held past P. A 6-cycle bubble
per MB is fitted to the bench. On the bench pictures, R1's model is
within 2.2 % of the RTL. R1b's model is 1–7 % low: 1 % on noisy content
and up to 7 % on mixed content with long escape levels.
`--rows 4`, max RSS ≤ 37 MB per run, one run at a time, `nice -n 19`.

1080p30 (budget 408, target ≤ 370 up to 1,100 bits/MB):

| | R1 (`--scheme r1`) | R1b |
|---|---:|---:|
| sweep, I4x4 at 1,100 bits/MB (full pipeline, steady) | 155 | 124 (S2-bound) |
| sweep, 1,700 / 2,000 bits/MB | 212 / 226 | 163 / 179 |
| budget, S3 alone at 1,100 bits/MB (I4 / I16 / P) | 155 / 159 / 154 | 119 / 123 / 119 |
| budget, S3 alone at 1,700 bits/MB (I4 / I16 / P) | 213 / 213 / 211 | 164 / 164 / 162 |
| corpus I frames, frame 0, worst steady (syn_noisy QP 12, 1,966 bits/MB) | 227 | 180 |

**30p fits with a wide margin either way.** R1 needs ≤ 163 cycles/MB up
to ~1,140 bits/MB, against the 370 target.

1080p60 (`--section p60`, 204 cycles/MB, 240 Mb/s CBR, IDR every 10,
8 refinement points):

| r (I/P bits) | I bits/MB | R1: I cycles/MB, I frame / T, lag | R1b: I cycles/MB, I frame / T, lag | P cycles/MB (both) |
|---|---:|---:|---:|---:|
| 3 | 1,225 | 166, 0.81 T, 0 | 128, 0.63 T, 0 | 168 |
| 4 | 1,508 | 192, 0.94 T, 0 | 145, 0.71 T, 0 | 168 |
| 5 | 1,751 | 213, **1.04 T**, 0.04 frame (2 input buffers) | 164, 0.80 T, 0 | 168 |

**With R1b, 60p fits.** Every frame takes ≤ 0.82 T with one input frame
buffer; P frames are S1-bound at 168 cycles/MB. That holds as long as
S3 at 1,750 bits/MB stays under ~190 cycles/MB. The RTL measures 160
(noisy, the worst case); the model gives 164 on corpus content. With 24
refinement points 60p still does not fit, because S1 is at 232.

## R3b: S1 area pass, S2 MB overlap, right-column-first reconstruction

Done before the intra-core integration (R4) to keep PLAN.md §13's limit
of one core in ≤ ~50 % of the LUTs. Commits 55e8d60 (S1), 040077f and
1125732 (S2).

### Changes
- **S1** (`s1_intra.v`, `s1_sad64.v`): one prediction generator,
  time-multiplexed over the modes, one 4×16 row group per SAD pass. The
  source sits in LUT-RAM (one registered read per group). The
  prediction is a 3-way select of registers (V row, H/DC per-block
  register, plane rows). It goes into the SAD unit unregistered and
  folds into the PE subtractor LUTs. Plane: 16 accumulator lanes, one
  row per cycle, instead of 2 × 64 parallel adders and clips. The MB
  parameters are serial. SAD PE: |a − b| = (d ^ s) + s.
- **s2_ipred**: two issuing MBs (the older first). A block of the newer
  MB waits for the older MB's block of the same index and for the
  blocks that read its edge registers. Top-row parameters (b, column
  terms) are computed serially at MB setup. Left-dependent ones are
  computed in 3 cycles as before; the plane row base advances by c per
  row. New broken variant `IP_BROKEN_OVL`.
- **s2_inv**: the deferred-block reader serves the right column first
  (luma 5, 7, 13, 15, chroma 17, 19, 21, 23). The bounded wait, the DC
  pairing and the `s2_qarb` grants are unchanged.

### Result
yosys `synth_xilinx -flatten` (`-I rtl/h264`). LUT = LUT1–6, INV
separate. Depth = longest LUT/CARRY4/MUXF path after removing FFs and
RAMs (`ltp`), a proxy only (no P&R).

| Module | LUT before → after | INV | FF | LUT-RAM | depth |
|---|---:|---:|---:|---:|---:|
| s1_intra + s1_sad64 | 11,315 → **4,900** | 631 → 51 | 4,576 → 4,293 | 220 → 88 RAM32M (+9 RAM128X1S) | 24 → 20 |
| s2_ipred | 3,678 → 3,219 | 161 → 26 | 2,371 → 2,188 | 57 → 210 RAM32M | 12 → 13 |
| s2_xform (incl. s2_inv) | 6,104 → 6,110 | 32 → 32 | 3,081 | 74 RAM32M, 44 RAM64M | 48 (after) |

s2_ipred's per-MB context arrays map to LUT-RAM. Forced into FFs it
would use 3,557 LUT + 78 RAM32M (3,723 FF, depth 14): about 190
LUT-equivalents less in total, at one more level of depth. It is left as
LUT-RAM.

Cycles (no gaps, no back-pressure; s2_ipred `t5_throughput`, 8×3 MBs,
steady state):

| | before | after |
|---|---:|---:|
| I4x4, cycles/MB | 159 | **112.7** |
| I16 (random modes), cycles/MB | 164 | **125.6** |
| loop latency L (s2_xform 15 + predictor 3) | 18 | 18 |
| S1 alone, cycles/MB | 88 | 90 |
| `intra` t4, noisy (24 I4x4) / flat (21 I16), S2 cycles/MB | 158.8 / 163.5 | 114.4 / 133.8 |

I16 misses the ~120 target by ~6 cycles/MB. Every block goes through
s2_inv's reader at 4 cycles each (96 cycles/MB). An I16 MB's luma waits
for its own DC set, and the next MB waits for the right column after it.

### Checks
s2_xform 6/6, s2_ipred 5/5, intra 4/4 (S1 records and all three costs
bit-exact to `decide_mb()`; every RTL-built stream decodes exactly in
ffmpeg), checkers 17/17. Recon and levels are checked against the same
models as before. Broken variants all fail: `s2_broken.py` 5/5,
`ipred_broken.py` 6/6, including `IP_BROKEN_OVL`. A separate RTL-vs-RTL
comparison of the old and new S1 matched exactly on 225 MBs
(random/smooth/flat, QP 0–51, 1×1 to 5×3 pictures, random gaps): every
record, the three costs and each mode's SAD.

Tools to rerun these measurements are in `sim/h264/tools/r3b/` (see its
README): `s1_eq.sh` (old-vs-new S1 against git revision 4e22ae0),
`s1_cyc.sh` (S1 cycles/MB) and `synth.sh` (capped yosys area and depth).

## R4: intra core integrated and conformance-tested (2026-12-11)

`rtl/h264/h264_core.v` (S1 → S2 → `h264_coefbuf` → S3) is built and
simulated for the first time: a cocotb/Icarus bench of the whole core
(`sim/h264/run.py core`), the Verilator model
(`sim/h264/verilator/build_core.sh`, `tb_core.cpp`) under
`regress.py --profile new`, and 1080p single frames
(`sim/h264/core_1080.py`). All RTL is at R3b's final state (2d0ed7c)
plus the R4 commits below.

### Benches and builds

- **cocotb, whole core** (`sim/h264/test_core.py`, 5 tests). Pictures of
  1×1 to 4×3 MBs, IDR and non-IDR I frames, QPs over 0–51, random input
  gaps and NAL/recon back-pressure. Every slice NAL must equal
  `bitstream.py`'s encode of the model (`intra.encode_frame`: S1 decision
  and S2 levels) byte for byte, and the recon must equal the model's.
  The status counters must agree and every SIM checker in the core and
  its blocks must read 0. Each sequence must decode in ffmpeg to the RTL
  recon. Abort paths: a misplaced `pix_eol` (t4) and `wd_limit` 16 (t5)
  both drop the frame with the right error flag, and the next IDR is
  exact.
- **Verilator model**: `--lint-only` is clean with the build flags.
  `build_core.sh`: peak RSS ~370 MB, under 3 minutes on the shared VM.
  Speed is ~18 s of simulation per 1080p frame.
- **Smoke** (64×48, QP 28): one frame plain and with
  `TB_GAP_MAX=4 TB_BP=0.3`, then two frames with `TB_IDR_INTERVAL=1` and
  with `=10` (with gaps and back-pressure). ffmpeg was silent and
  decode == `rec.yuv` in all four.

### Bugs found and fixed

| # | Where | Symptom / how found | Fix | Commit |
|---|---|---|---|---|
| 1 | `h264_coefbuf` | `co_ready` came from `co_blk` while s2_xform's coefficient FIFO was empty (stale data, X in simulation). Found by the first cocotb core run: vr_check / liveness "valid/ready is X". | `co_ready` qualified by `co_valid` | 7acdd7f |
| 2 | `h264_core` S1 adapter | Throughput. s1_intra loads only in its LOAD phase, and the one-register adapter fed it at the input rate (one row per 4 beats), so S1 needed ~96 + 66 cycles/MB. Found by the cocotb smoke's cycles/MB (202.8 on 3×2 MBs). | Finished S1 rows go through a 32-row LUT-RAM FIFO; the next MB arrives while S1 analyses the current one (same smoke: 165.0) | 7acdd7f |
| 3 | `s1_intra` | Verilator 5.032 internal error (V3Delayed "Multiple Write refs on LHS of NBA") on an NBA to `i4sad[{…, blk_of(k5, …)}]` in a loop. Found by `verilator --lint-only`. | Index written out as bits; no functional change (intra bench 4/4) | eb7bc97 |
| 4 | `h264_core` status | `st_max_mb_cycles` counted from `start`, so it always reported the first MB's fill latency (~350–390). Found in the STAT lines. | Now the largest interval between consecutive MB records into S3 | 541fb40 |
| – | `h264_core` | Context-store BRAM copies were uninitialised (X in Icarus on MB row 0, where the store is never used) | Zero init (BRAM init). Later frames start with stale contents, which the multi-frame tests cover | 7acdd7f |

The S3 blocks `h264_mbwriter`, `h264_packer` and `h264_pack_arb` now
export `sim_n_err`, counting their `$display` errors too. The core sums
these with the totals of `h264_coef_feed`, `h264_cavlc`, S1 and S2.

**MB tag on `co_*`: not added.** h264_coefbuf assigns MBs from per-index
sequence counters, plus a queue of I16 MBs for block 24. That is exact
given s2_xform's per-index order: a block slot is owned until its recon,
and the quantiser is in order. A tag would need a field through s2_fwd,
s2_quant and the DC units, whose 20-bit tag has no free bits, and an MB
number from s2_ipred. No test has found a mis-assigned beat.

### Regression (`regress.py --profile new`, Verilator)

| run | options | cases | result |
|---|---|---:|---|
| `r4_quick_s1` | `--quick` (52 QPs, 8 sources, QCIF/CIF/208×120 × 3 frames + 2 × 1080p) | 54 | **54/54** |
| `r4_quick_gap4_bp05` | `--gap-max 4`, `TB_BP=0.5` | 54 | **54/54** |
| `r4_quick_s2` | `--seed 2` | 54 | **54/54** |
| `r4_quick_s3_gap2_bp03` | `--seed 3 --gap-max 2`, `TB_BP=0.3` | 54 | **54/54** |
| `r4_qprand_12f` | `--seed 4`, 12 frames (IDR at 0 and 10), `TB_QP_RANDOM=1`, `--gap-max 2`, `TB_BP=0.2`, small sizes | 14 | **14/14** |

Pass means: ffmpeg `-xerror` prints nothing; every frame decodes equal to
the core's recon (plain decode, deblocking off in the stream); and no
checker or core error flag is set.

### 1080p, frame 0 of each source, vs the old core

`sim/h264/core_1080.py`, one IDR frame per case, 1920×1080 (padded to
1088). The old core's numbers are frame 0 of `build/h264/runs/*_6b`
(`hh_qp<QP>/stream.264`): bits of that slice NAL, and PSNR/SSIM of its
normal decode (deblocking on). The new stream has deblocking off. All
24 cases are ffmpeg-silent with decode == recon.

| source | QP | bits/MB | cycles/MB | max MB interval | PSNR-Y | SSIM-Y | old bits/MB | old PSNR-Y | Δ bits | Δ PSNR-Y |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| crowd_run | 12 | 1298 | 135.6 | 257 | 49.25 | 0.9959 | 1256 | 48.18 | +3.3 % | +1.07 |
| crowd_run | 20 | 712 | 120.4 | 257 | 41.92 | 0.9787 | 676 | 40.99 | +5.3 % | +0.93 |
| crowd_run | 28 | 330 | 122.7 | 268 | 35.76 | 0.9329 | 317 | 35.01 | +3.9 % | +0.75 |
| old_town | 12 | 1188 | 135.3 | 268 | 49.24 | 0.9944 | 1157 | 48.17 | +2.7 % | +1.07 |
| old_town | 20 | 583 | 122.2 | 268 | 41.77 | 0.9687 | 540 | 40.77 | +7.8 % | +1.00 |
| old_town | 28 | 174 | 122.2 | 268 | 36.01 | 0.8917 | 174 | 35.46 | +0.0 % | +0.55 |
| minecraft | 12 | 732 | 131.1 | 250 | 51.18 | 0.9970 | 721 | 50.38 | +1.4 % | +0.80 |
| minecraft | 20 | 440 | 124.7 | 257 | 44.53 | 0.9894 | 435 | 43.54 | +1.0 % | +1.00 |
| minecraft | 28 | 221 | 127.8 | 257 | 37.65 | 0.9562 | 220 | 36.85 | +0.5 % | +0.80 |
| csgo | 12 | 100 | 133.7 | 268 | 54.11 | 0.9969 | 120 | 54.05 | −16.9 % | +0.06 |
| csgo | 20 | 56 | 133.0 | 268 | 50.94 | 0.9960 | 91 | 49.96 | −38.8 % | +0.98 |
| csgo | 28 | 36 | 131.2 | 250 | 45.93 | 0.9934 | 74 | 44.18 | −51.2 % | +1.75 |
| fractal | 12 | 205 | 133.6 | 268 | 55.62 | 0.9980 | 237 | 55.08 | −13.5 % | +0.54 |
| fractal | 20 | 128 | 133.6 | 268 | 49.93 | 0.9955 | 160 | 50.28 | −19.8 % | −0.35 |
| fractal | 28 | 78 | 133.1 | 268 | 44.80 | 0.9910 | 112 | 44.04 | −30.3 % | +0.77 |
| graphics | 12 | 119 | 125.5 | 250 | 62.71 | 0.9999 | 161 | 61.67 | −26.1 % | +1.04 |
| graphics | 20 | 87 | 126.3 | 245 | 54.55 | 0.9991 | 127 | 52.02 | −31.6 % | +2.53 |
| graphics | 28 | 58 | 125.4 | 245 | 47.29 | 0.9959 | 94 | 46.35 | −38.2 % | +0.93 |
| noisy | 12 | 1949 | 180.0 | 214 | 49.19 | 0.9976 | 1971 | 48.13 | −1.1 % | +1.05 |
| noisy | 20 | 1344 | 145.2 | 245 | 41.60 | 0.9859 | 1363 | 40.58 | −1.4 % | +1.01 |
| noisy | 28 | 736 | 127.8 | 250 | 33.83 | 0.9125 | 708 | 32.71 | +4.0 % | +1.12 |
| vhs_old_town | 12 | 1714 | 171.4 | 187 | 49.19 | 0.9965 | 1717 | 48.14 | −0.2 % | +1.05 |
| vhs_old_town | 20 | 1126 | 129.8 | 248 | 41.62 | 0.9795 | 1111 | 40.63 | +1.3 % | +0.99 |
| vhs_old_town | 28 | 507 | 124.5 | 268 | 33.96 | 0.8760 | 451 | 32.95 | +12.5 % | +1.01 |

Quality and bits:
- **Camera and noisy content: about the same bits (−1 % to +8 %; vhs QP 28
  +12.5 %) for +0.55 to +1.1 dB PSNR-Y** at the same QP. The new mode
  decision is SAD + λ·bits over V/H/DC (I4x4) and all four I16 and chroma
  modes (D3, D4), and the new core has no deblocking; which of these
  accounts for how much was not separated. At equal QP, the new core
  spends a few % more bits on
  natural content and buys ~1 dB with them. A rate-matched (BD-rate)
  comparison was not run.
- **Synthetic and game content: 14–51 % fewer bits and 0 to +2.5 dB**
  (one exception: fractal QP 20, −0.35 dB at −20 % bits). These are flat
  areas that I16 and chroma plane/DC code cheaply.

### Cycles/MB vs budget and the cycle model

- **Every 1080p frame is well within budget.** The worst is 180.0
  cycles/MB (noisy QP 12, 1,949 bits/MB), against ≤ 370 up to 1,100
  bits/MB and 408 for 1080p30. Up to 1,344 bits/MB every frame is ≤ 146,
  which is also under 1080p60's 204 cycles/MB.
- **The largest MB-to-MB interval is ≤ 268 cycles** (record into S3; one
  frame-start transient aside). There are no per-MB stalls beyond the
  pipeline's.
- **Low bit rates are bound by S2's loop.** Mostly I4x4 frames run at
  120–128 cycles/MB (S2 I4x4 alone: 112.7). I16-heavy synthetic frames
  run at 131–134 (S2 I16: 125.6). The rest is frame fill and drain:
  ~350 cycles to the first MB record, plus the drain at the end.
- **High bit rates are bound by S3** (CAVLC + packer): 145 at 1,344, 171
  at 1,714 and 180 at 1,949 bits/MB.
- The cycle model (`cycle_model.py --section corpus`) uses the old
  core's MB statistics (4 middle MB rows of frame 0, so its bits/MB
  differ from the table above). At the as-built L = 18 it predicts 149–151
  cycles/MB for every S2-bound frame, against 120–134 measured: it is
  pessimistic because R3b's two-MB overlap is faster than its S2 model.
  For the S3-bound frames it agrees within 2–4 %: noisy QP 12 185 vs 180,
  vhs QP 12 174 vs 171, noisy QP 20 150 vs 145. At L = 14 it predicts
  128–141, close to the measured S2-bound numbers.

| source | QP | RTL bits/MB | RTL cycles/MB | model bits/MB (old core, 4 rows) | model L = 18 | model L = 14 |
|---|---:|---:|---:|---:|---:|---:|
| crowd_run | 12 | 1298 | 135.6 | 1438 | 151 | 141 |
| crowd_run | 28 | 330 | 122.7 | 397 | 150 | 129 |
| minecraft | 12 | 732 | 131.1 | 937 | 149 | 138 |
| csgo | 20 | 56 | 133.0 | 146 | 149 | 128 |
| graphics | 20 | 87 | 126.3 | 71 | 149 | 128 |
| noisy | 12 | 1949 | 180.0 | 1966 | 185 | 185 |
| noisy | 20 | 1344 | 145.2 | 1356 | 150 | 144 |
| vhs_old_town | 12 | 1714 | 171.4 | 1746 | 174 | 174 |
| vhs_old_town | 20 | 1126 | 129.8 | 1136 | 150 | 129 |

### Not done in R4
- No yosys or P&R (by rule). The S1 row FIFO adds 32 × 128 bit of
  LUT-RAM (~22 RAM32M); it replaces a 128-bit register. h264_coefbuf's
  area is not measured yet.
- No long sequences or stress runs (by rule). The longest is 12 frames,
  at small sizes.
- The 1080p frames were single IDR frames without gaps or back-pressure.
  Back-pressure was covered at small sizes and in the two 1080p quick
  cases.

## Track P: P pictures (step 7), phase 1 blocks and phase 2 integration (2026-12-11)

P slices are in the new core: P_L0_16x16 and P_Skip with even integer MVs,
one reference, predictive ME (skip MV, mvp, zero, A, B, C, co-located,
then a ±2 ring), P-vs-intra decision on SAD + λ·bits, and the reference
store on the spec 4.2 channels. The design and its as-built notes are in
[h264-pframes.md](../h264-pframes.md) ("As built: Track P phase 1",
"Phase 2 as built").

### Blocks (phase 1, `rtl/h264/p/`)
`p_mvpred` (MV predictor, P_Skip MV, co-located store), `p_refwin`
(window cache, refill, aligner), `p_recwr` (recon → MB-tiled writes),
`p_me`, `p_pdec`, `p_mc`, `p_s1` (S1 P path). Each has a cocotb bench
against the Python models (`mvpred.py`, `refstore.py`, `me.py`), and its
broken variants all fail. Aligner area pass: `p_refwin` 6,254 → 3,168
LUT, depth unchanged. The ME has its own `s1_sad64` (orchestrator
decision (a); +1,570 LUT, 790 FF).

### Integration (phase 2)
`h264_core` gained `ref_base`/`rec_base` and both 4.2 channels. `rec_*`
is now a monitor. Changes in the blocks:
- `s1_intra` exports its costs;
- `s2_ipred` has an inter path (prediction from S1's buffer, inter
  rounding in `s2_xform`);
- `h264_coefbuf` carries kind, skip and mvd.

S3 needed no change: it already handled P. Benches:
- **cocotb `run.py core`: 7/7.** The 5 intra tests are unchanged, plus a
  P smoke and P sequences. These cover object motion, noisy static
  content with an IDR at 10, scene cuts, an odd pan and 1-MB-wide/high
  pictures, with input gaps, NAL back-pressure and memory latency/gaps.
  Every slice is byte-exact against the model (`me.encode_p_frame`,
  `check_pframes.p_slice_nal`), the recon is exact and ffmpeg decode ==
  recon.
- **Block benches still green:** `s2_xform` 6/6, `s2_ipred` 5/5, `intra`
  4/4, `s3` 3/3 and the `p_*` benches. `s2_broken` and `ipred_broken`
  still catch their variants.
- **Verilator** (`build_core.sh`, peak RSS 359 MB): `tb_core.cpp` codes
  non-IDR frames as P (`TB_P=0`: I only). It has a C++ memory model of
  both channels: latency, gaps, readiness and poison.

### Regression (`regress.py --profile new`, Verilator, IDR every 10)

| run | options | cases | result |
|---|---|---:|---|
| `tp_p20_smoke` | 20 frames, QCIF/CIF, QP 12/22/30/40 | 4 | **4/4** |
| `tp_quick_s1` | `--quick` (P frames 1, 2 of each case; 2 × 1080p IDR) | 54 | **54/54** |
| `tp_quick_intra_only` | `--quick`, `TB_P=0` | 54 | **54/54** |
| `tp_quick_s2_gap4_bp05_mem` | `--seed 2 --gap-max 4`, `TB_BP=0.5`, memory latency 20–120, gaps 0.3, ready 0.7 | 54 | **54/54** |
| `tp_300f_small` | 300 frames, QCIF/CIF/208×120, QP 0/12/22/32/42/51, fractal / graphics / noisy | 6 | **6/6** |
| `tp_1080_p3` | 1080p, 3 frames (IDR + 2 P), QP 28, crowd_run / minecraft | 2 | **2/2** |

Pass means: ffmpeg `-xerror` silent, every frame decodes equal to the
core's recon, no checker or error flag, and no poison hit.

### P-frame cycles/MB and MB mix (`tb_core`, whole frames, no stalls)

| source | size | QP | I cycles/MB | P cycles/MB mean | P max | largest MB interval (P) | P bits/MB | P_Skip | P16 | intra |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| crowd_run | 352×288 | 22 | 122.3 | 127.0 | 127.5 | 233 | 470 | 7.4 % | 84.8 % | 7.7 % |
| crowd_run | 352×288 | 32 | 124.4 | 126.9 | 127.2 | 233 | 164 | 25.7 % | 66.9 % | 7.3 % |
| old_town | 352×288 | 22 | 119.9 | 128.2 | 128.4 | 198 | 164 | 31.4 % | 67.9 % | 0.7 % |
| old_town | 352×288 | 32 | 126.5 | 128.0 | 128.2 | 198 | 40 | 51.7 % | 47.3 % | 1.0 % |
| minecraft | 352×288 | 22 | 120.5 | 123.2 | 126.3 | 250 | 371 | 8.0 % | 60.1 % | 31.9 % |
| minecraft | 352×288 | 32 | 126.3 | 124.1 | 127.5 | 274 | 115 | 13.7 % | 56.7 % | 29.7 % |
| csgo | 352×288 | 22 | 136.2 | 127.7 | 128.1 | 269 | 3 | 94.5 % | 3.4 % | 2.1 % |
| csgo | 352×288 | 32 | 141.2 | 127.6 | 127.7 | 221 | 2 | 97.2 % | 0.6 % | 2.2 % |
| crowd_run | 1920×1080 | 28 | 122.7 | 125.6 | 126.1 | 274 | 233 | 11.8 % | 68.8 % | 19.5 % |
| minecraft | 1920×1080 | 28 | 127.8 | 124.5 | 124.8 | 274 | 184 | 23.2 % | 31.4 % | 45.4 % |

CIF: 12 frames each (IDR, 9 P, IDR, P). 1080p: 3 frames. P16 here means
coded P_L0_16x16; P_Skip MBs are the coded skips.

- **P pictures run at 123–128 cycles/MB**, inside the S1-bound target of
  ~115–130 and under 1080p60's 204. They are barely slower than I
  pictures (120–141). With the ME on its own SAD unit, S1's P path (~112
  cycles per MB) runs beside `s1_intra`, and S2's loop sets the pace, as
  in I pictures.
- **The largest MB-to-MB interval is ≤ 274 cycles.**
- **Bits:** at 1080p QP 28 a P picture costs 233 bits/MB on crowd_run,
  against 330 for its I picture (R4 table), and 184 against 221 on
  minecraft. The P mix explains the small savings: the ±2-pel search
  finds motion only near a predictor (see h264-pframes.md P5, "Found").
  Minecraft P pictures are 45 % intra at 1080p.

### Not done
- Odd MVs with bilinear chroma (U1: not needed for the exit).
- The coarse search, which is a later TODO in PLAN.md.
- No P&R. No yosys run of the whole core.
- No soak runs, by rule.
- The 300-frame runs cover synthetic sources only, because the corpus
  clips have 30 frames.

## Steps 8–9 (no P&R): area, throughput, quality vs x264 (2026-12-11)

Everything here is at HEAD 48ab64d (Track P, step 7 ticked). No
place-and-route and no soak runs, by rule. The raw data, yosys `stat`
files and the area table are in
[data/p6b-steps8-9/](data/p6b-steps8-9/). Tools:
- `sim/h264/tools/r3b/synth.sh`, extended: `RSS_MAX_KB`, `HIER=1` and
  `LIBS` (black-box submodules);
- `sim/h264/eval_6b.py`, new: core vs x264 sequences and the BD-rate.

About 32 minutes of simulation in all: the quality runs 19 min, the
extra throughput and static points 7.5 min, and the Verilator build.

### Step 8: area (yosys `synth_xilinx`, per block)

**Not run: the whole-core flat synthesis.** Its precondition never held.
The VM had 2.6–2.7 GB available the whole time, against the ≥ 3 GB the
run needs (no nextpnr was running). Instead, each top-level instance of
`h264_core` was synthesised on its own (`synth.sh`,
`synth_xilinx -flatten`, default parameters, which equal the core's),
and the results were summed. Every block peaked under 300 MB RSS, so
the flat run probably needs ~1–1.5 GB; re-run it on a quiet VM. The
core's own glue logic was synthesised with all submodules as black
boxes (`LIBS=…`).

The sum is slightly pessimistic. No constants propagate across the block
boundaries, and every block port is kept.

LUT-RAM/SRL is counted in LUT-equivalents: RAM32M/RAM64M = 4,
RAM128X1S = 2, SRL16E = 1. Depth is `ltp`, the longest LUT/CARRY4/MUXF
path with FFs and RAMs removed: a proxy, as in R3b.

| block | LUT (logic) | LUT-RAM/SRL (LUT-eq.) | FF | CARRY4 | BRAM36 | DSP48 | depth |
|---|---:|---:|---:|---:|---:|---:|---:|
| `s2_xform` (fwd, quant, ldc, 2 × cdc, inv, FIFOs, arbiter) | 6,105 | 486 | 3,081 | 791 | 0 | 8 | **48** |
| `s1_intra` (incl. its `s1_sad64`) | 4,853 | 376 | 4,293 | 743 | 0 | 0 | 21 |
| `s2_ipred` | 3,332 | 840 | 2,198 | 287 | 0.5 | 0 | 14 |
| `p_refwin` | 3,164 | 39 | 2,991 | 105 | 36 | 13 | 12 |
| `h264_cavlc` | 2,532 | 56 | 1,575 | 121 | 0 | 0 | 19 |
| `p_s1` (mvpred, me, pdec, mc) | 2,155 | 820 | 2,464 | 169 | 4.5 | 2 | 13 |
| `s1_sad64` (the ME's own) | 1,568 | 8 | 786 | 384 | 0 | 0 | 7 |
| `h264_mbwriter` | 1,275 | 116 | 771 | 113 | 0 | 0 | 11 |
| `h264_packer` | 1,044 | 28 | 363 | 41 | 0 | 0 | 21 |
| `h264_coefbuf` | 1,043 | 52 | 831 | 15 | 1 | 0 | 11 |
| `h264_core` glue (S1 row FIFO, context store, control) | 369 | 136 | 658 | 71 | 2 | 1 | – |
| `p_recwr` | 297 | 0 | 544 | 54 | 4 | 1 | 13 |
| `h264_slicehdr`, `h264_pack_arb`, `h264_coef_feed` | 167 | 55 | 70 | 21 | 0 | 0 | ≤ 9 |
| **total** | **27,904** | **3,012** | **20,625** | 2,915 | **48** | **25** | |

`s2_xform` by submodule (`HIER=1`):

| `s2_inv` | `s2_ldc` | `s2_quant` | `s2_fwd` | 2 × `s2_cdc` | glue + FIFOs + `s2_qarb` |
|---:|---:|---:|---:|---:|---:|
| 1,872 | 1,273 | 954 (8 DSP) | 911 | 524 | 342 |

**Against the targets:**

**Logic LUTs.** 27.9k logic LUTs is **52.5 % of 53,200**, and 30.9k LUT
with the LUT-RAM is 58 %. Both are over PLAN.md §13's "up to ~50 %"
(≈ 26k).

**LUT sites.** The limit is measured in nextpnr LUT sites (D9). For the
old core, sites were ~1.6× logic LUTs (8,453 sites for 4.4k logic +
0.8k LUT-RAM). If that ratio held here, the core would take ~45–49k
sites: 85–93 % on its own. That ratio is only a pessimistic bound: it
may well be lower for a large, register-rich design. Only P&R can
settle it. Step 8's LUT item stays open until P&R measures it.

**Against the spec §6 estimate** (17.5k nominal, 23k at +30 %): 27.9k
logic is 21 % over even the pessimistic figure.
- **The overruns:**
  - **S2: 9.4k vs 4.1k estimated.** `s2_xform` alone is 6.1k vs 2.4k:
    the 16-wide inverse transform (1.9k), a fully parallel luma DC
    Hadamard (1.3k) and two chroma DC units.
  - **P path: 6.9k vs ~3.0k.** `p_s1` + `p_refwin` + the ME's own SAD
    unit; that SAD unit (+1.6k) was a later decision (AB16).
  - **`h264_coefbuf`: 1.0k vs 0.2k.**
- **Close to the estimate:** S1 intra (4.9k vs 4.6k with the input
  buffer and mode decision), S3 (5.0k vs 4.2k), and BRAM (48 vs 45). DSP is 25 vs 10:
  `p_refwin` uses 13, probably for address arithmetic. DSPs are not
  scarce (220).

**Mode A + mode B in one bitstream (PLAN.md §9): no.**
- Mode A alone: the core's ~31k LUT-eq + the rest of the design per §9
  (HDMI RX/TX, audio, colour + raster→MB, DDR/AXI: 9–13k) ≈ 40–44k,
  75–83 % in yosys LUTs.
- Mode B (4× JPEG-LS + tiler: 12–25k) on top gives 52–69k, over 53.2k.
- **The two-bitstream fallback applies.**
- **Mode A alone needs a P&R check:** at the old 1.6× site ratio it would
  not fit either.

**Timing flag (D9): `s2_xform` depth 48**, against ≤ 21 for every other
block. The longest path runs through `s2_quant`'s shift → clamp
(`s2_quant.v` ~118–129) and carry chains in the same cycle. It is the
first candidate for a pipeline register when P&R reports Fmax.

**Area options, if P&R confirms the core is too big.** No RTL was
changed; the user decides. In order of preference, given D9 (timing
before area) and D10 (60p headroom):

| # | option | saves (est.) | cost |
|---|---|---:|---|
| A1 | Move the large LUT-RAM buffers to BRAM with registered outputs: `s2_ipred` (210 RAM32M), `p_s1` (205), `s1_intra` (88), the core's S1 row FIFO (34) | ~2.1k LUT-eq | ~6–10 BRAM36 (48 used, 140 available), +1–2 cycles latency on those reads; helps timing (D9). Needs a check that no buffer relies on async or multi-port LUT-RAM reads |
| A2 | `s2_ldc`: 4-wide instead of 16-wide luma DC Hadamard | ~0.7k LUT, ~0.5k FF | +~8–12 S2 cycles on I16 MBs only (I16 S2 ≈ 126 → ~136 cycles/MB; within 204) |
| A3 | One `s2_cdc` shared by Cb and Cr | ~0.26k LUT, 0.25k FF | a few cycles of chroma DC latency per MB; mostly hidden by the MB overlap |
| A4 | Narrower `s2_inv` (4-wide vertical) | ~0.8–1.0k | raises the I4x4 loop latency L (AB1: L = 18 now; the model keeps I frames < 204 up to L ≈ 22). Risky for 60p |
| A5 | One SAD unit shared by intra and ME (the spec's original plan) | 1.57k LUT, 0.79k FF | P-frame S1 ≈ 200 cycles/MB: fits 1080p30, **loses the 60p headroom** (D10). Last resort, like the aligner trim in D9 |
| A6 | CAVLC K = 1 | ~0.3k | bitstream path 241 vs 155 cycles/MB at 1,100 bits/MB (D11): breaks 60p at high rates. Not recommended |

**Recommendation:**
1. Take the nextpnr LUT-site count first, from the next P&R run done for
   other reasons.
2. If mode A + platform is ≤ ~75 % of sites, do nothing.
3. If it is over, apply A1, then A2/A3 (~3k LUT-eq together, no
   throughput or 60p cost).
4. Keep A4/A5 for last.
5. Mode B uses its own bitstream in any case.

### Step 8: throughput, cycles/MB vs bits/MB (I and P pictures)

All 1080p, `tb_core` whole frames, no gaps or back-pressure, memory
model at its defaults. The data:
- R4's 24 I frames;
- this step's 10-frame quality sequences (crowd_run, old_town,
  minecraft, QP 20–38; 3-frame all-intra runs);
- graphics and static, 10 frames at QP 26;
- the gap fillers for P > 1,100 bits/MB: 2-frame IDR + P runs of all 8
  regression sources at QP 12 and 20, plus noisy / vhs_old_town /
  crowd_run at QP 4.

That is 222 frames in all: 77 I and 145 P. cycles/MB = (start → done) / 8160,
so frame fill and drain are included.

| bits/MB | I frames | I cycles/MB max (mean) | P frames | P cycles/MB max (mean) | largest MB interval |
|---|---:|---:|---:|---:|---:|
| 0–250 | 41 | 135.1 (127.6) | 96 | 130.4 (126.5) | 281 |
| 250–600 | 20 | 127.0 (123.9) | 33 | 129.5 (126.3) | 276 |
| 600–1,100 | 7 | 131.1 (123.2) | 7 | 127.5 (125.9) | 274 |
| 1,100–1,600 | 4 | 145.2 (136.5) | 4 | 146.0 (135.5) | 274 |
| 1,600–2,100 | 3 | 180.0 (173.7) | 3 | 181.0 (173.7) | 250 |
| 2,100–2,800 | 2 | 205.8 (200.1) | 2 | 206.7 (201.1) | 247 |

High-rate points (frame 1 = P, frame 0 = I, same QP):

| source | QP | I bits/MB | I cycles/MB | P bits/MB | P cycles/MB | P intra MBs |
|---|---:|---:|---:|---:|---:|---:|
| crowd_run | 12 | 1,298 | 135.6 | 1,232 | 133.6 | 43 % |
| old_town | 12 | 1,188 | 135.3 | 1,132 | 132.5 | 52 % |
| vhs_old_town | 12 | 1,714 | 171.4 | 1,725 | 172.1 | 88 % |
| noisy | 12 | 1,949 | 180.0 | 1,952 | 181.0 | 100 % |
| crowd_run | 4 | 1,916 | 169.6 | 1,873 | 168.1 | 47 % |
| vhs_old_town | 4 | 2,390 | 194.4 | 2,407 | 195.5 | 90 % |
| noisy | 4 | 2,722 | 205.8 | 2,725 | 206.7 | 100 % |

- **≤ 370 cycles/MB up to 1,100 bits/MB: holds with a wide margin on the
  whole regression corpus.**
  - The worst frame at ≤ 1,100 bits/MB is 135.1 cycles/MB (an I frame);
    the worst P frame is 130.4.
  - Across all 222 frames the worst is 206.7, at 2,725 bits/MB.
  - The covered sources are the 4 corpus clips (crowd_run, old_town,
    minecraft, csgo), the 4 synthetic ones and a static picture, in I and
    P.
- **≤ 204 cycles/MB (1080p60): holds up to ~2,400 bits/MB** (vhs QP 4,
  P: 195.5). Only noisy at QP 4 (2,725 bits/MB, ~670 Mb/s at 30 fps)
  exceeds it, at 205.8 / 206.7. That is far above 240 Mb/s.
- **P pictures cost the same cycles as I pictures** at the same bits/MB.
  Up to ~1,100 bits/MB S2 sets the pace (~125–130); above that, S3. The
  largest MB-to-MB interval is ≤ 281 cycles.
- The K = 4 CAVLC item is not needed: CAVLC never limits throughput
  below 1,100 bits/MB.

### Step 9: quality vs x264 Baseline (PSNR-Y, SSIM-Y, BD-rate)

**Content.** crowd_run, old_town (old_town_cross) and minecraft at 1080p,
from source frame 0 (corpus clips are 1080p50; consecutive frames).
- **IDR-10:** 10 frames, 1 I + 9 P.
- **All-intra:** 3 frames.
- Core QPs 20/26/32/38. Every core stream is ffmpeg-silent with
  decode == recon.

**x264 settings.** `libx264 -profile:v baseline -preset medium -tune psnr
-qp QP`, the same QPs, `keyint=min-keyint=10` (or 1), `scenecut=0`, with
deblocking on (default) and off (`no-deblock=1`).
- x264's default ipratio puts its I frames ~3 QP lower; BD-rate is
  rate-matched, so this does not bias it.
- PSNR-Y/SSIM-Y are ffmpeg's `psnr`/`ssim` over the whole sequence.

**BD-rate.** The core vs x264 (Bjøntegaard, cubic fit of log rate over
the overlapping PSNR-Y range; positive = the core needs more bits for
the same PSNR-Y):

| clip | IDR-10 vs x264 (deblock on) | IDR-10 vs x264 (deblock off) | all-intra vs x264 (on) | all-intra vs x264 (off) |
|---|---:|---:|---:|---:|
| crowd_run | +105.0 % | +100.7 % | +12.6 % | +13.1 % |
| old_town | +107.7 % | +94.6 % | +10.6 % | +13.7 % |
| minecraft | +91.3 % | +89.0 % | +13.4 % | +14.7 % |
| **mean** | **+101 %** | **+95 %** | **+12.2 %** | **+13.8 %** |

Rate/quality points (Mb/s at 30 fps):

IDR-10:

| clip | QP | core Mb/s | core PSNR-Y | core SSIM-Y | x264 Mb/s | x264 PSNR-Y | x264 SSIM-Y | x264 no-deblock Mb/s | PSNR-Y |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| crowd_run | 20 | 148.1 | 40.62 | 0.9740 | 105.6 | 41.21 | 0.9734 | 106.2 | 41.26 |
| crowd_run | 26 | 74.0 | 35.84 | 0.9355 | 43.3 | 36.58 | 0.9411 | 43.5 | 36.54 |
| crowd_run | 32 | 36.1 | 31.70 | 0.8784 | 19.2 | 32.76 | 0.8986 | 19.4 | 32.67 |
| crowd_run | 38 | 16.4 | 28.01 | 0.7880 | 8.6 | 29.17 | 0.8242 | 8.7 | 29.02 |
| old_town | 20 | 124.7 | 40.80 | 0.9648 | 100.2 | 40.95 | 0.9624 | 101.0 | 41.10 |
| old_town | 26 | 38.8 | 36.15 | 0.8983 | 16.3 | 36.23 | 0.8914 | 17.1 | 36.19 |
| old_town | 32 | 12.3 | 33.34 | 0.8485 | 4.0 | 34.48 | 0.8661 | 4.0 | 34.39 |
| old_town | 38 | 4.9 | 30.60 | 0.7866 | 2.0 | 32.51 | 0.8282 | 2.0 | 32.46 |
| minecraft | 20 | 89.1 | 43.77 | 0.9876 | 63.1 | 44.37 | 0.9888 | 63.1 | 44.43 |
| minecraft | 26 | 52.3 | 38.60 | 0.9644 | 31.5 | 38.97 | 0.9664 | 31.6 | 38.94 |
| minecraft | 32 | 26.2 | 34.05 | 0.9104 | 12.9 | 34.52 | 0.9171 | 13.0 | 34.48 |
| minecraft | 38 | 11.3 | 30.54 | 0.8182 | 5.1 | 31.23 | 0.8422 | 5.3 | 31.21 |

All-intra (3 frames):

| clip | QP | core Mb/s | core PSNR-Y | core SSIM-Y | x264 Mb/s | x264 PSNR-Y | x264 SSIM-Y | x264 no-deblock Mb/s | PSNR-Y |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| crowd_run | 20 | 177.0 | 41.90 | 0.9787 | 216.5 | 44.87 | 0.9879 | 216.5 | 44.94 |
| crowd_run | 26 | 99.2 | 37.05 | 0.9458 | 123.4 | 39.44 | 0.9611 | 123.4 | 39.55 |
| crowd_run | 32 | 54.8 | 32.80 | 0.8931 | 66.3 | 35.06 | 0.9213 | 66.3 | 35.09 |
| crowd_run | 38 | 28.9 | 28.93 | 0.8061 | 35.2 | 31.15 | 0.8568 | 35.2 | 31.03 |
| old_town | 20 | 143.0 | 41.77 | 0.9687 | 189.9 | 44.69 | 0.9834 | 189.9 | 44.75 |
| old_town | 26 | 57.1 | 37.03 | 0.9100 | 81.0 | 38.75 | 0.9314 | 81.0 | 38.97 |
| old_town | 32 | 25.6 | 34.02 | 0.8585 | 31.7 | 35.46 | 0.8781 | 31.7 | 35.46 |
| old_town | 38 | 13.7 | 31.10 | 0.7956 | 16.2 | 32.91 | 0.8340 | 16.2 | 32.76 |
| minecraft | 20 | 106.5 | 44.57 | 0.9895 | 124.7 | 47.30 | 0.9941 | 124.7 | 47.73 |
| minecraft | 26 | 64.7 | 39.28 | 0.9687 | 78.2 | 42.00 | 0.9822 | 78.2 | 42.15 |
| minecraft | 32 | 34.6 | 34.54 | 0.9166 | 41.6 | 36.79 | 0.9457 | 41.6 | 36.86 |
| minecraft | 38 | 16.6 | 30.79 | 0.8216 | 19.9 | 32.63 | 0.8691 | 19.9 | 32.65 |

**Bits per frame at fixed QP, I vs P (IDR-10, 1080p).** P = mean of
the 9 P frames. x264 = mean kbit/frame of its whole IDR-10 sequence at
the same `-qp`, deblocking on.

| clip | QP | I kbit | P kbit | P/I | I bits/MB | P bits/MB | P_Skip | intra in P | x264 kbit/frame |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| crowd_run | 20 | 5,809 | 4,839 | 0.83 | 712 | 593 | 0.0 % | 35.2 % | 3,520 |
| crowd_run | 26 | 3,253 | 2,381 | 0.73 | 399 | 292 | 6.6 % | 21.1 % | 1,442 |
| crowd_run | 32 | 1,799 | 1,137 | 0.63 | 221 | 139 | 20.8 % | 17.1 % | 641 |
| crowd_run | 38 | 954 | 503 | 0.53 | 117 | 62 | 34.6 % | 15.8 % | 286 |
| old_town | 20 | 4,754 | 4,089 | 0.86 | 583 | 501 | 0.0 % | 52.4 % | 3,339 |
| old_town | 26 | 1,897 | 1,225 | 0.65 | 232 | 150 | 2.2 % | 33.4 % | 543 |
| old_town | 32 | 855 | 361 | 0.42 | 105 | 44 | 44.3 % | 7.8 % | 133 |
| old_town | 38 | 456 | 130 | 0.29 | 56 | 16 | 63.5 % | 6.2 % | 66 |
| minecraft | 20 | 3,588 | 2,901 | 0.81 | 440 | 356 | 18.8 % | 50.7 % | 2,102 |
| minecraft | 26 | 2,173 | 1,695 | 0.78 | 266 | 208 | 21.9 % | 49.0 % | 1,049 |
| minecraft | 32 | 1,161 | 840 | 0.72 | 142 | 103 | 26.4 % | 44.9 % | 429 |
| minecraft | 38 | 556 | 357 | 0.64 | 68 | 44 | 41.7 % | 36.0 % | 172 |

**P_Skip on static and desktop-like content** (10 frames, QP 26, IDR-10).
- **graphics:** the regression's testsrc2, mostly static with moving
  elements.
- **static:** its frame 0 frozen (`eval_6b.py` source `static`); a
  desktop with nothing moving.

| source | I bits/MB | P bits/MB | P_Skip | intra in P | P16 | P cycles/MB max |
|---|---:|---:|---:|---:|---:|---:|
| graphics | 65.3 | 56.2 | 88.1 % | 9.9 % | 2.0 % | 126.5 |
| static | 65.3 | 1.33 | **97.7 %** | 2.3 % | 0.0 % | 127.2 |

**Findings:**
- **All-intra: the core is ~12–14 % behind x264 Baseline.** That is
  close, given V/H/DC-only I4x4, SAD decision and no RDO/trellis.
- **IDR-10: the core needs ~2× x264's rate** (+89 to +108 %). The gap is
  almost all in P pictures.
  - P frames cost 65–86 % of an I frame at QP 20–26. x264's whole IDR-10
    sequence averages less per frame than the core's P frames.
  - 6–52 % of P MBs fall back to intra (16–52 % at QP ≤ 26).
  - This matches the Track P note ("the ±2-pel search finds motion only
    near a predictor"). Even integer MVs only, no sub-pel, and one
    16×16 partition add to it.
  - old_town (a slow pan at 50 fps, so sub-pel and odd motion) is the
    clearest case: 0 % skip and 52 % intra at QP 20.
  - The planned odd-MV and half/quarter-pel items, and the coarse-search
    TODO, are the levers. SATD (Phase 9) is a smaller one.
- **Deblocking on or off in x264 barely matters at these rates.** BD
  moves by 2–13 points, and x264 without deblocking is the fairer match
  for the core, which runs with it off. That supports the plan to keep
  the core's deblocking off.
- **At 240 Mb/s the gap is less important**, as PLAN.md §3 expects.
  crowd_run QP 20 needs 148 Mb/s for 40.6 dB.
- **Static content:**
  - 97.7 % of the MBs are P_Skip, and a P frame costs ~1.3 kbyte
    (0.3 Mb/s at 30 fps).
  - The remaining 2.3 % (~190 MBs) are re-coded as intra in every P
    frame, with identical bytes each frame.
  - **Traced (2026-12-11): not an RTL or model bug.** It is the
    specified decision rule (P4 with the untuned `SKIP_SAD_THR`).
    - `me.py` on the whole static picture gives the RTL's counts
      exactly: 192 intra MBs in P1, then 187 in every later frame.
      On a 24×8-MB crop (MB columns 0–23, rows 28–35), tb_core and
      the model both give 7 intra MBs per P frame, at the same
      positions.
    - **Positions:** all 187 are I4x4, spread over rows 1–67 (none in
      row 0). Nearly all sit in four MB columns: 0 (65 MBs, the left
      picture edge), 20 (61), 80 (28) and 100 (15), plus 8 others.
      They are flat areas below a vertical chain of intra MBs. The
      last MB row (padding rows 1080–1087) is not special: 3 MBs.
    - **Mechanism:** the I frame leaves a flat reconstruction offset
      in these MBs. For example, MB (0,29) has source 81 everywhere
      and reconstruction 83. A ±2 DC offset is inside the inter dead
      zone: at QP 26 a flat offset quantises to zero below ~2.7. P16
      with the zero MV therefore has CBP 0 and would be P_Skip, with
      the same reconstruction.
    - **Why intra wins instead:** S1 estimates intra on *source*
      neighbours (left and inside the MB; only the top row comes from
      the reconstruction). Horizontal prediction from the source left
      column costs SAD 0, so only the top-row blocks see the offset.
      The intra estimate is therefore low, while the real intra MB
      predicts from the reconstruction and re-codes the same offset.
      That gives the same reconstruction, so the same costs every
      frame: a fixed point, hence identical bytes.
    - **Numbers for MB (0,29), QP 26, λ16 = 74:**
      - SAD at the zero/skip MV: 512 (2/pel), above `SKIP_SAD_THR[26]`
        = 403 (Qstep/8 = 1.57/pel), so there is no forced skip;
      - cost at the zero MV 16·512 + 74 = 8266, best P cost 7982 (MV
        (2,0), SAD 448);
      - intra I4 cost 1770 + 4λ = 2066 (I16: 8414), so intra wins.
    - **Over all 187 MBs:** zero-MV SAD 409–544 (median 512), median
      intra cost 2732, median P cost 7982. Each such MB costs ~57 bits,
      which is nearly all of the 1,339-byte P frame.
    - **Lever:** with the threshold at Qstep/4 (806 at QP 26), the
      model gives 100 % P_Skip on frames 1 and 2 (0 intra out of 8160).
      For a flat offset the dead zone is ~2.7/pel at QP 26
      (≈ Qstep/4.7), so Qstep/4 (3.15/pel) is slightly looser than it.
      A forced skip that keeps coefficients is coded as P16, which is
      harmless (P4). This is a tuning change for
      every source, so it waits for the corpus tuning that P4 / decision
      4 of docs/h264-pframes.md already plan. A skip bias would also
      work.
    - **Fixed (2026-12-11):** `SKIP_SAD_THR` = Qstep/6; see "P-mode
      decision tuning" below.
- **Not done:**
  - VMAF;
  - more clips or frames (time budget);
  - x264 at other presets;
  - SSIM BD-rate (the SSIM figures are in the tables).

## Step 8: first P&R attempt (2026-12-11)

The whole mode A core went through flat synthesis and nextpnr packing for the
first time. Placement was stopped by the user's decision (see below), so
**Fmax is not measured**. The packed design was then analysed for the LUT
count.

**Flow.** `TOP=core REV=HEAD rtl/h264/eval/pnr.sh`:
- `h264_core` (RTL at fc310de, including the tuned `p_pdec.v`) in the
  harness `rtl/h264/eval/h264_core_timing_top.v`. Four 64-bit LFSRs drive
  every input from flip-flops; all 507 output bits are registered and
  XOR-reduced to two pins.
- `synth_xilinx -flatten -abc9`, then nextpnr-xilinx (himbaechel) with a
  10 ns clock (`pynq_z1_core_timing.xdc`).
- `STAGE=pack` stops after packing and runs `rtl/h264/eval/lut_sites.py`.
- One yosys bug had to be avoided: its DSP packer asserts
  (`xilinx_dsp.cc:400`) when it absorbs a flip-flop with a nonzero init
  value. The harness LFSRs feed `mb_width * mb_height` directly, so they no
  longer have init values.

**Runs** (nice 19, one at a time):

| step | wall | peak RSS | result |
|---|---:|---:|---|
| yosys flat synthesis | 251 s | 1,058 MB | done |
| nextpnr, 100 MHz | 1,356 s | 1,046 MB | stopped (SIGTERM) during simulated-annealing refinement |
| nextpnr `--pack-only` | 11 s | 671 MB | done |

**Placement.** HeAP took 903 s, 857 s of it in strict legalisation. The
run was stopped at about 09:20 by the user's decision: at "93 %" LUT
use it was unlikely to finish. Fmax and the critical paths are still open.

### Resources

| | yosys per-block sum (no P&R) | yosys flat (core + harness) | harness alone | nextpnr packed |
|---|---:|---:|---:|---:|
| logic LUT (LUT1–6) | 27,904 | 27,599 + 455 INV | 187 | see below |
| LUT-RAM/SRL (LUT-eq.) | 3,012 | 2,994 | 0 | 2,946 sites (5,630 cells) |
| FF | 20,625 | 21,339 | 864 | 21,339 (20 %) |
| CARRY4 | 2,915 | 2,903 | 0 | 2,973 (22 %) |
| BRAM36 | 48 | 47 + 2 × RAMB18 | 0 | 48 (34 %) |
| DSP48E1 | 25 | 25 | 0 | 25 (11 %) |
| nextpnr `SLICE_LUTX` | | | | **49,968 / 53,200 (93 %)** |
| LUT sites, upper bound (`lut_sites.py`) | | | | **35,720 (67.1 %)** |

The harness costs 187 LUTs and 864 FFs. It has no carry chains, so none of
the LUT1 cells below come from it.

### Why nextpnr reports 93 %: 16,575 LUT1 cells

yosys produced 32 LUT1 and 455 INV. nextpnr's packer adds the rest.

| LUT1 cause | cells | LUT sites taken |
|---|---:|---:|
| CARRY4 **DI** feed-through (`pack_carry.cc`) | 11,313 | **0**: the 5LUT half of the carry position, whose 6LUT holds S |
| CARRY4 **S** feed-through | 4,691 | 4,691 |
| inverters (yosys INV → LUT1) | 467 | (in yosys's count already) |
| carry zero feeds, LUT1 buffers, MUXF7 feeds | 104 | ~100 |

Drivers of the feed-through inputs:
- **DI:** a constant 0 (4,538: incrementers, S = a, DI = 0), an FF
  (2,562), another CARRY4 (1,036), a LUT that has other loads (2,471).
- **S:** a constant 0 (1,618) or 1 (239), an FF (1,054), a 6-input LUT
  (1,025), a LUT5 with other loads (400), a CARRY4 (236), a DSP (108).

**1. Counting artefact (most of the 93 %).** In
`print_utilisation` and in `check_part_limits` (`part_resources.cc`), nextpnr
counts every `SLICE_LUTX` *cell*. The denominator, though, counts only 6LUT
bels: `getBelHidden` hides the 5LUT halves. So two cells that share one site
count twice:
- the 11,370 LUTs on a carry's DI (5LUT);
- the second `RAMD32` of each pair (2,636).

Counting sites instead gives at most **35,720 LUT sites (67 %)**:
- 11,682 used carry positions, each one site (S on the 6LUT, DI on the
  5LUT);
- 21,044 logic LUTs outside the carry chains;
- 2,946 LUT-RAM sites;
- 48 SRL.

It is an upper bound because it assumes no two independent LUTs share a
site. The packer only pairs LUT6_2 halves, so it is probably close.

The same artefact explains the old core's "1.6 × sites per logic LUT" (step
8 above). The pessimistic 45–49k estimate there should be read as ≈ 36k.

**`check_part_limits` must be fixed before the platform is added.** It calls
`log_error` once the cell count passes 53,200. The core alone is at 49,968
cells, so mode A plus the platform (+9–13k LUT) would be refused at pack time,
even though it needs only ~45–49k sites.

**2. Real overhead: S route-throughs, 4,691 sites (8.8 %).** On silicon,
a carry's S input comes only from its position's O6, so a LUT is needed
whenever S is not the output of a ≤ 5-input, single-load LUT. Vivado needs
the same route-through LUT for the FF-, DSP- and CARRY4-driven S inputs
(~1.4k) and for constant S. Two parts could be recovered:
- The **~1.4k S inputs driven by a LUT6 or a multi-load LUT5.** The packer
  limits the S LUT to 5 inputs, so that it shares the site's 5 inputs with
  the DI LUT. The DI input can instead come from the site's AX–DX bypass pin
  (the `xCY0` mux). Then the DI feed-through goes away and the S LUT may be
  a full LUT6.
- The **1,857 constant-S positions** (S = 0 or 1). These come from how
  yosys maps the carries (carry-out and extension bits), not from nextpnr.
  Not investigated further.

**No option avoids it.** No `--vopt` option touches carry packing; the
available ones are fasm, xdc, placement, delay-matrix, hold-fix, replicate,
pre-placement, pr-window, clock-tree, bram-place and place-metrics. On the
yosys side, `-nocarry` would replace every CARRY4 with LUT logic, which is
worse, and `-abc9` does not change the carry mapping.

### Tool fixes (not applied: pinned submodule; the user decides)

| # | change | where | size | effect |
|---|---|---|---|---|
| T1 | Count LUT *sites*: in `check_part_limits`, leave out cells constrained to a 5LUT bel (carry DI feeds, LUT6_2 O5 halves, the second RAMD32 of each pair). In `print_utilisation`, or a xilinx-specific log line, after placement count positions with a 6LUT or 5LUT bound. | `himbaechel/uarch/xilinx/part_resources.cc`, `common/kernel/design_utils.cc` (or a uarch hook) | ~30–50 lines | Report says ~67 % instead of 93 %. **Needed so that mode A + platform is not refused** at > 53,200 cells. No change to the netlist. |
| T2 | Carry DI from the AX–DX bypass instead of a 5LUT feed-through, when the bypass pin is free (not used by an FF's bypass input). Then the S LUT may have 6 inputs: move or duplicate it into the site. | `pack_carry.cc` (feed-through choice), `fasm.cc` (`ACY0`… mux bits), `xilinx_place.cc` (site validity: AX shared with the AFF bypass) | ~150–250 lines, plus a hardware check | −11.3k cells (counting), up to −1.4k sites (~2.7 %). Also removes a LUT delay from every DI path. **Done, see below; hardware check passed.** |

### T2 applied: carry DI from the slice bypass pin (2026-12-11)

nextpnr is now the project's fork (`vendor/nextpnr.md`): branch
`carry-di-bypass` of https://github.com/meatbag-18a/nextpnr, commit
`f29e8ae` on openXC7 `12b4fb4`.

**Change.**
- `pack_carry.cc` leaves a DI on its net unless a single-load LUT1–5 drives
  it and fits beside the S LUT. The router then brings that DI in on
  AX–DX: the bypass leg of the `[A-D]CY0` mux, which is the bit-clear
  default, so `fasm.cc` needed no change.
- The S LUT may then be a LUT6.
- `assign_cell_tags` records a bypassed DI in the carry's `x_sigs`. The
  slice check already arbitrates those against the flip-flop D bypass and
  the F7/F8 selects.
- Exception: the chain root's position A keeps a LUT on DI, because CYINIT
  holds AX there (constant CYINITs are routed to AX too).

**Core** (same `top.json`, `--pack-only`; `lut_sites.py`, whose DI
accounting now follows the bypass rule; it reproduces the old 35,720):

| | before | T2 |
|---|---:|---:|
| `SLICE_LUTX` cells (nextpnr's 53,200 limit) | 49,968 (93.9 %) | **38,446 (72.3 %)** |
| LUT1 cells | 16,575 | 5,039 |
| DI feed-throughs | 11,313 | 1,045 (10,293 DIs on the bypass) |
| S route-throughs | 4,691 | 3,423 |
| LUT6 driving S from its carry position | 0 | 878 |
| LUT sites, upper bound | 35,720 (67.1 %) | **34,491 (64.8 %)** |

- The site gain (−1,229) is close to the ~1.4k estimated above.
- The cell count, the one `check_part_limits` refuses designs on, drops
  by 11.5k. That gives mode A + platform room even before T1.
- The remaining DI feed-throughs are chain-root A positions and DIs whose
  driver could not share the position.
- Every DI that came from a feed-through loses a LUT delay; Fmax not yet
  measured.

**Checks without hardware** (`rtl/h264/eval/carry_test/run.sh`, design
`carry_test_top.v`): 13 carry units, each with a gate-level reference:
- counters;
- `a[15:0] + b` (constant-0 DI);
- adders with FF-fed DI;
- an adder with CYINIT from a net;
- a subtractor;
- an adder tree (DI from CARRY4 outputs);
- an adder whose DI LUT has other loads;
- an accumulator;
- a comparator;
- an adder with a 6-input LUT on S.

Results:
- `check_ref_cones.py`: no reference bit is computed through a CARRY4.
  abc9 sees through the CARRY4 whitebox and had merged references with
  the chains they check while they shared operand registers. The references
  now read inverted copies.
- RTL simulation (`tb_carry_test.v`, iverilog): no mismatch over 3,000
  steps, BTN0 is detected, BTN1 clears.
- P&R with the new binary routes. Fmax is reported at 86–91 MHz for the
  125 MHz clock because every path is a 16-cycle multicycle path. Pack-only
  against the old binary: 2,159 → 1,747 cells, 1,731 → 1,690 sites.
- `check_carry_di.py` on the routed netlist: all 428 DI and S pins are on
  their yosys nets, and every S comes from its own position's 6LUT. The
  router used AX–DX for exactly the 412 bypassed DIs (201 of them constant
  0) and O5 for the other 16.
- Bitstream: bit2fasm round trip, frames rebuilt from it identical to
  nextpnr's; the carry mux features match.

Routed, same netlist, old binary (`.orig`) against new:

| | openXC7 `12b4fb4` | T2 `f29e8ae` |
|---|---:|---:|
| `SLICE_LUTX` cells | 2,159 | 1,747 |
| LUT sites occupied after placement | 1,362 | 1,265 (−7 %) |
| DI from the own 5LUT / from AX–DX | 428 / 0 | 16 / 412 |
| Fmax (multicycle design, see above) | 85.2 MHz | 86.4 MHz |

Both pass `check_carry_di.py` and the frame round trip. The Fmax figures
come from paths that the design times over 16 cycles, so they show only
that nothing got worse. The new binary is installed as
`pynq/opt/bin/nextpnr-himbaechel`; the old one is kept as `.orig`
(`vendor/nextpnr.md`).

**Hardware check: passed** (2026-12-11, 10:55, the user on the PYNQ-Z1; bitstream built with the
installed fork binary `b8e4f39e…`, loaded over JTAG into SRAM): steps 3 and 4 below
behaved as specified (LD0 blinking, LD1 on, LD2 off, LD3 half-lit; BTN0
lights LD2, BTN1 clears it). Procedure, with the new nextpnr installed:
1. `source pynq/env.sh; rtl/h264/eval/carry_test/run.sh` writes
   `build/carry_test/carry_test_top.bit`.
2. Load it over JTAG: `openFPGALoader -c digilent
   build/carry_test/carry_test_top.bit` (the H16 sysclk runs without the
   PS).
3. Pass: LD0 blinks about once a second, LD1 on, LD2 off, LD3 half-lit
   (stimulus running), for at least 10 s.
4. Hold BTN0, which corrupts one reference: LD2 comes on and LD1 goes off.
   Press BTN1: LD2 off and LD1 on again.

LD2 coming on without BTN0 means a carry unit disagrees with its
reference: T2 (or the flow) is wrong on silicon.

### Verdict on area

- **The area problem is mostly the RTL; the tool adds ~9 %.**
  - Measured in sites, the core is ~35.7k LUT sites (67 %), against the
    ~50 % target (26.6k).
  - yosys's own count is already 30.6k LUT-eq (58 %). The rest is the
    4.7k S route-throughs, of which at most ~1.4k could be recovered by T2.
- **Mode A + platform** (9–13k LUT): ~45–49k sites (84–92 %). It needs T1
  in any case, plus the RTL area options above (A1, then A2/A3, ~3k
  LUT-eq). Those are being applied separately.
- **Timing caveat for the next P&R:** every carry chain currently has a
  feed-through LUT on its DI inputs and on 4.7k of its S inputs. Each adds
  a LUT delay plus routing to the paths into the carry chains.

### Run 2: full P&R at 100 MHz (2026-12-11)

`TOP=core REV=HEAD rtl/h264/eval/pnr.sh`, seed 1. RTL at bdcf736, the same
as fc310de. nextpnr is the pinned binary, before T2:
`pynq/opt/bin/nextpnr-himbaechel`, sha256 `a982ec4a…0c394fd1`.

| step | wall | peak RSS | result |
|---|---:|---:|---|
| yosys flat synthesis | 408 s | 1,059 MB | same netlist as above |
| nextpnr: HeAP 1,281 s (1,202 s strict legalisation), SA 511 s, then router2 | 2,559 s | 1,798 MB (router) | **routing did not converge**; stopped at iteration 29 by the user's decision |
| nextpnr `--no-route` rerun, same seed, for the path report | 1,578 s | 1,097 MB | the same placement and estimate |

A second nextpnr, a T2 test of the full core, ran alongside from 10:04 to
10:09; it was stopped. Available memory fell to ~770 MB; the 500 MB guard
was not reached.

**Post-placement estimate: 57.65 MHz** (worst slack −7.35 ns at 10 ns; the
place-metrics estimate is −7.42 ns, 57.4 MHz). This is before routing, so
the real figure would be lower.

**Slack histogram** (66,954 timed endpoints):

| slack | endpoints |
|---|---:|
| below −4.8 ns | < 600 |
| −4.8 to −0.6 ns | ~2,600–3,700 |
| −0.6 to +0.26 ns | ~1,500–1,700 |

Connections with negative slack: 23,462 of 193,832.
- 6,780 of them are worse than −3 ns.
- 829 are worse than −5 ns.

So 100 MHz is missed widely, not by one path.

**Routing (router2), overuse by iteration:**

| iteration | 1 | 2 | 3 | 4 | 5 | 8 | 10 | 12 | 15 | 18 | 21 | 24 | 27 | 29 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| overused wires | 69,465 | 24,126 | 9,913 | 5,436 | 3,632 | 1,856 | 1,562 | 1,385 | **1,362** | 1,516 | 1,741 | 2,125 | 2,841 | 3,389 |

The minimum was at iteration 15. Overuse then rose steadily, so the router
diverged. The placement is congested:
- the 200 worst paths have a mean wire length 15 × their start-to-end
  distance;
- 1,110 failing connections are longer than 50 tiles;
- routing is 65 % of the delay on the worst paths.

**LUT occupancy, measured** (`lut_sites.py` on the placed design):
**32,214 LUT sites (60.6 %)**. 26,282 cells sit on 6LUT bels and 23,686 on
5LUT bels; nextpnr's report still says 49,968 / 53,200 (93 %). The placer
paired more LUTs into shared sites than the 35.7k upper bound assumed.

### Critical paths (post-placement, 200 worst)

The 200 worst paths fall into four families. Delays are nextpnr estimates.
The paths were traced on the placed netlist, and through yosys's netlist
for the RTL names.

| # | family (start → end) | paths in the 200 | worst slack | delay (cell + route) | levels | RTL |
|---|---|---:|---:|---|---|---|
| 1 | `h264_cavlc` `lkind` → `a_rbc[*]`, `a_emask` | 15 | **−7.42** | 19.57 = 8.24 + 11.33 ns | 33 hops: 3 LUT, then **8 one-CARRY4 adders in series** (each with an S route-through), then 4 LUT | `h264_cavlc.v` 171–207: analysis stage 1 (L → A). `b_sig` mask → `b_below` → `popc16` (a ripple of adders) → `b_zl` → `cavlc_rb()` → `a_rbc`, all for 16 positions in one cycle |
| 2 | core `cxr1_addr` / `s1_intra` block index → `u_s1.chm[*]`, `bc_r[*]` | 37 | −5.66 | 17.37 = 6.11 + 11.26 ns | 22 hops: ~8 LUT (neighbour-mode mux), a 17-bit add, 2 compares, then the `chm` write | `s1_intra.v` 509–530 and 596: `chm` lookup of the left/top block → `pm` → `cv0..2 = SAD + λ(pm)` → `cv1 <= bc`, `cv0 <= bc` → `bm` → `chm[db] <= bm`. A block-to-block recurrence (I4x4 most-probable mode) |
| 3 | harness LFSR (`rst`) → `u_x.u_ldc.h[*][*]` | 28 | −5.43 | 18.19 = 6.45 + 11.74 ns | 20 levels: 10 LUT, 5 + 2 CARRY4, 3 LUT | `s2_ldc.v` 113–145: butterfly operands `h[ix[…]]` (a 16:1 mux by a computed index), then add/sub, then the write to `h[ix]`. The start is partly a **harness artefact**: `rst = &r[7:0]` is combinational in the harness (2 LUT levels plus a huge fan-out), and yosys folds `rst` into D logic |
| 4 | `u_x.u_cdc_r.dcc_set_tog` / `dcb_free_tog` → `u_x.u_inv.hr[*][*]` | **120** | −5.36 | 16.52 = 5.63 + 10.89 ns | 21 levels: 13 LUT, 7 CARRY4, 1 LUT | `s2_inv.v` 118–222: DC-valid toggles → `dcok` → `cand` → 24-way priority `pick` → `t_blk` → `bs[{t_blk,t_row}]` read and `dcv` mux → `rv0..3` → `e0..e3` (add) → `hr` (add). Scheduling, read and two adder levels in one cycle |

The suspected `s2_quant` Qe stage (yosys depth 48) is **not** among the 200
worst paths after placement: its CARRY4 chains are short in delay.

**RTL fixes that would be needed for ≥ 100 MHz.** None is applied: the
RTL is being changed for A1/A2. Families 1–4 each need about 6–7 ns
removed. With routing at ~65 % of the delay, each needs roughly half its
logic levels cut, and the placement needs to be less congested.
1. **CAVLC (family 1):** one more register stage in analysis stage 1, i.e.
   `b_sig`/`b_below`/`b_nb` registered before `b_zl` and `cavlc_rb`. The
   other way is to replace the 16 popcounts with a prefix count built from
   a 4-bit LUT compressor. This adds +1 cycle of CAVLC latency per block;
   throughput is unchanged.
2. **`s1_intra` mode decision (family 2):** take the adders out of the
   recurrence. Precompute `SAD_k + λ1` and `SAD_k + λ4` for the next block
   one cycle earlier, and select them by `pm`. Then only the neighbour mux,
   two compares and the `chm` write remain in the loop. No cycle is
   added.
3. **`s2_inv` input (family 4, 120 of the 200 paths):** register the
   scheduler's decision (`take`, `t_blk`, `t_row`, `t_byp`) before the
   `bs` read, or split `e`/`hr` into two stages. Either adds +1 to the S2
   latency. L is 18 now, against a limit of ~22 (AB1), so it fits;
   cycles/MB need re-checking.
4. **`s2_ldc` butterfly (family 3):** register the operands that `ix`
   selects before the add, or use fixed wiring per pass instead of
   `h[ix[…]]` (A2, being implemented, already changes this unit). Also
   **register `rst` and `start` in the harness** before the next run: they
   are combinational ANDs of LFSR bits now, an artefact on these paths.
5. **Congestion:** wire is 65 % of the delay, and the router failed at
   60.6 % LUT sites. That points to local density (the HeAP placer spends
   94 % of its time in strict legalisation) more than to total area. A1/A2
   and T2 (fewer cells) should help; a congestion-driven placement
   (`--placer-heap-congestion-spread`) is a candidate option to try. That
   is not a seed sweep.

### Run 3 (T2 binary, same netlist) (2026-12-11)

An A/B of run 2 with only nextpnr changed:
- the T2 fork, `carry-di-bypass` f29e8ae, sha256 `b8e4f39e…2c85e6f4d06`;
- run 2's `top.json` unchanged, the same seed 1, XDC, chipdb and options;
- no memory guard, nice 19.

Output is in `build/h264/pnr_core_t2/`. The first start, under the guard,
was restarted after 20 s.

**Packing:**
- 10,293 carry DI inputs come from the bypass pins;
- 1,102 S LUTs were moved into the carry site and 176 duplicated (run 2:
  922 and 162);
- LUT1 cells: 5,039 (run 2: 16,575);
- `SLICE_LUTX` cells: **38,446 / 53,200 (72 %)** (run 2: 49,968, 93 %).

LUT sites after placement were not measured, because the run was stopped
before it wrote the design.

**Placement:**
- HeAP took 2,861 s, 2,790 s of it in strict legalisation (run 2: 1,281 s).
  The VM was busier, with RTL benches running alongside.
- SA took 437 s.
- **Post-placement estimate 52.94 MHz** (run 2: 57.65).
- Worst slack −8.9 ns (run 2: −7.35). A new cluster of about 168 endpoints
  lies at −7.0 to −8.0 ns. Below −0.6 ns there are about 3,000–4,500
  endpoints (run 2: ~2,600–3,700).

**Routing:**
- router2 iteration 1: 75,935 overused wires (run 2: 69,465).
- The user stopped the run at 12:04 right after that iteration, 3,830 s
  wall, peak RSS 1,646 MB.

**Conclusion (user's verdict).** T2 cuts the cell count by 11.5k and makes
the utilisation report honest. On this netlist it does **not** improve
timing or congestion: the post-placement Fmax is 4.7 MHz lower and the
first-iteration overuse is 9 % higher. It is not the high-leverage fix. The
timing work stays with the RTL fixes in run 2's list, plus the congestion.
A separate analysis of the new −7 ns cluster and of the congestion uses
this run's `place_metrics.txt` and `place_hops.txt`.

### Run 3 cluster and congestion (2026-12-11)

The analysis uses runs 2 and 3 and a third placement of the same `top.json`
(bdcf736, seed 1, 10 ns XDC). Its sources:
- the `place_metrics`/`place_hops` files;
- run 2's `placed.json`;
- yosys's `top.json`, to map cells to RTL registers;
- router2 heatmaps from the third run.

The third run ("T2 fit", below; `build/h264/pnr_core_t2fit/`) was stopped by
the user during router iteration 3. Scripts and intermediate data are in
`build/h264/cl_scratch/`. Slack against the 1080p60 clock (~11 ns) is the
10 ns figure + 1.0 ns.

**The run-3 cluster is run 2's family 3, placed worse. T2 is not on it.**
- All 200 worst paths start at one harness flip-flop, LFSR bit `a[7]`.
- They go through `rst = &r[7:0]`, which is combinational in bdcf736's
  harness and registered since fa73f14. The rst decode's three LUTs zig-zag
  across the die: hops of 47, 41 and 69 tiles.
- They then cross one 109-tile hop (2.2 ns) on the 1,045-fanout rst net
  into the `s2_ldc` butterfly's `h[ix]` index logic, and end at
  `core.u_x.u_ldc.h[*][*]`.
- Worst path: 21.4 ns = 7.7 ns cell + 13.7 ns route, 20 hops, 450 tiles of
  wire for a 132-tile span. Run 2's family 3 was 17.8 ns, 311 tiles.
- Slack: −9.06 ns at 10 ns, −8.06 ns at 11 ns (run 2's worst: −7.42 /
  −6.42).
- The histogram bucket at −8.0 to −7.0 ns holds 168–335 endpoints: one `*`
  stands for 168.
- **No hop of the worst paths enters a CARRY4 DI pin**, in runs 2, 3 or the
  third run (40 / 20 / 40 paths with hop detail). The DI-bypass hypothesis
  does not hold for the cluster.

Outside that one cone, run 3's placement was not worse than run 2's:

| (place-metrics, all timed connections) | run 2 | run 3 |
|---|---:|---:|
| failing at 10 ns | 23,462 | 22,061 |
| failing at 11 ns (≤ −1 ns) | 17,085 | 16,640 |
| criticality²-weighted wire (tiles) | 88,449 | 57,491 |
| mean connection length (tiles) | 20.99 | 20.84 |
| ≤ −5 ns (the rst cone) | 829 | 3,655 |

The worst cluster is not a stable property of the RTL. In the third run
the 200 worst paths are a different family:
- `u_x.dq_tag` → `u_x.u_inv.hr` (family 4), −9.26 ns;
- hops of 121, 88 and 57 tiles.

Each placement scatters whichever family lands in the overfull region (see
density below). Those families are now fixed in RTL (A1, A2, 39a3716,
40170b9), and the harness `rst` is registered, so a HEAD netlist will not
show this cluster.

**Where the congestion is.**

LUT-site occupancy per 8×8-tile bin (run 2's `placed.json` against
prjxray's CLB grid):
- 90–100 % in nearly every bin of x 56–176, y 0–120;
- the PL strip below y ≈ 120 (all x) and the left-bottom corner are almost
  empty (0–4 %).

The core uses 60.6 % of the device's LUT sites but sits at ~100 % local
density on two thirds of it.

Router2 heatmap, the third run's iteration 1 (77,122 overused wires):

| wire type | share of overuse |
|---|---:|
| LUT input pins (PINFEED / LUTINPUT) | 42 % |
| DOUBLE | 18.5 % |
| VQUAD | 11.6 % |
| SINGLE | 9.5 % |
| BENTQUAD | 7.6 % |
| VLONG / VLONG12 | 5.7 % |
| HQUAD / HLONG | 3.8 % |

- Pin density is the largest item. Vertical wires are 3–14× more overused
  than horizontal ones: the design is packed into a tall block.
- The overuse is spread over the occupied region (half of it in 67 of ~230
  occupied bins), a little hotter at x 96–111.
- By module (RUDY demand in the hottest 10 % of bins):
  - `u_s1` 20 %;
  - `u_x.u_inv` 11 %;
  - `h264_core` glue 10 %;
  - `u_ip` 9 %.
- `u_p.u_mc` (6.6k cells) and `u_s1.sm0` are spread over the whole occupied
  region.

**What drives it.**
1. **Placement density (the main driver).** HeAP's spreader counts both the
   6LUT and the 5LUT bel of every position (106,400 LUT bels). At the
   default `--placer-heap-beta 0.9` it therefore lets about 7 LUT cells per
   slice through, where an unpaired LUT needs a whole position (4 per
   slice).
   - The strict legaliser then has to spill cells far: legal wirelength is
     1.3–2× the spread wirelength in every HeAP iteration (1.29M → 2.51M,
     for example).
   - Legalisation takes 1,200–2,800 s.
   - The long hops on the critical paths come from this displacement.
2. **High-fanout select and control nets.** These are the nets with the
   most overuse and fanout:

   | net | fanout | span (tiles) | module |
   |---|---:|---:|---|
   | `u_win.l4_s[1:2]`, `l5_y2[1]`, `l5_m[0]` | 770–900 | ~100 | `p_refwin.v` |
   | `u_ip.lseq[0]` | 1,557 | 152 | `s2_ipred.v` |
   | `ly_tag_out[1:0]` | 1,409 | ~120 | `h264_core.v` |
   | `u_p.u_mc.ca[3]` | 1,100 | 83 | `p_mc.v` |
   | `s1_row[3:2]` | 884 | 107 | `h264_core.v` |
   | `u_s1.lbeat[2,4]` | ~880 | 93 | `s1_intra.v` |
   | `u_x.u_ldc.rnd`, `r_slot[0]` | | | |
   | harness rst | 1,045 | | fixed at HEAD |

   - `$PACKER_GND_NET` also ranks first by overuse: constant LUT inputs and
     bypassed constant carry DIs.
   - Nets of fanout ≥ 17 carry only ~7 % of the HPWL, but they span
     80–150 tiles and appear on many critical paths.
3. **Long buses across the block-RAM columns.**
   - `u_win.w2_a[8:0]` (fanout 72) and `w2_d[63:0]` (fanout 24) span 244
     tiles. They are the reference window's write address and data, sent to
     block RAMs in every BRAM column.
   - That is a little wire in total, but they are the longest nets.
4. Fanout-1–4 nets carry 80 % of the HPWL, so the bulk is volume. It
   becomes overuse through point 1.

**T2's own routing cost, and "T2 fit".** Of T2's 10,293 bypassed DIs (pack
of this netlist):
- 3,191 drive a net that is already an input of the S LUT at that position
  (~2,100 more where a LUT drives DI). With the 5LUT feed-through they
  shared that LUT pin; on the bypass each needs a second pin, AX–DX, into
  the slice.
- 4,532 are constants, routed to AX–DX instead of to a LUT pin.
- The bypass pins are also the flip-flops' D bypass. In run 2, 3,717 FFs
  (17 %) sat in carry slices with D on AX–DX; T2 takes those pins.

A fork option, `-o carry-di-bypass=fit|always` (default `always`, the
pinned behaviour), adds a `fit` mode. `fit` uses the bypass only where the
5LUT cannot hold DI:
beside a LUT6 on S, or when S and DI together need more than 5 inputs.
Pack of the same netlist:

| | run 2 (openXC7) | T2 (`always`) | T2 `fit` |
|---|---:|---:|---:|
| DIs on the bypass | 0 | 10,293 | 1,049 |
| `SLICE_LUTX` cells | 49,968 | 38,446 | 47,690 |
| LUT sites, upper bound | 35,720 | 34,491 | 34,491 |
| LUT6 on S / S route-throughs | 0 / 4,691 | 878 / 3,423 | 878 / 3,423 |

`fit` keeps all of T2's site gain. Placed and routed (third run):

| | run 2 | run 3 (T2) | T2 fit |
|---|---:|---:|---:|
| HeAP time (legalisation share) | 1,281 s | 2,861 s (busier VM) | 1,378 s |
| best legal / final SA wirelength | 1.73M / 1.47M | 1.84M / 1.62M | 1.88M / 1.64M |
| post-placement Fmax | 57.65 MHz | 52.94 MHz | 52.18 MHz |
| worst slack at 10 / 11 ns | −7.42 / −6.42 | −9.06 / −8.06 | −9.26 / −8.26 |
| connections failing at 10 / 11 ns | 23,462 / 17,085 | 22,061 / 16,640 | 25,954 / 19,792 |
| router overuse, iteration 1 / 2 | 69,465 / 24,126 | 75,935 / – | 77,122 / 34,601 |

**Verdict.**
- `fit` did not route better than T2 on this netlist.
- With one placement per variant, the binaries differ by less than HeAP's
  run-to-run spread: the three runs' best legal wirelengths differ by 8 %,
  and the worst cluster changes family.
- **The DI pin choice is not the lever; local density is.**
- The option goes into the fork with `always` as the default, so the
  installed behaviour is unchanged. `fit` stays available, because it keeps
  T2's site gain while restoring most of the cells that `check_part_limits`
  counts (T1).

**Next candidates** (for the HEAD netlist; none run yet):
1. **`--placer-heap-beta 0.5`** (flow option, no seed; taken into P&R
   run 4 on the HEAD RTL). With the doubled
   LUT bel count, 0.5 ≈ one LUT cell per position.
   - The design should spread into the empty third of the PL.
   - The legaliser should stop spilling: legal wirelength ≈ spread.
2. **`-o replicate=on`**: the fork's post-placement flip-flop replication
   (k-means over the sinks, up to 4 copies). It applies to the high-fanout
   registered selects above.
3. **RTL fanout relief** on the nets in the table above (register copies
   per consumer group, with yosys `keep` so they aren't merged back):
   - `p_refwin.v`;
   - `s2_ipred.v`;
   - `h264_core.v`;
   - `p_mc.v`;
   - `s1_intra.v`.

### Run 4 (timing fixes, A1/A2, heap beta 0.5, old binary) (2026-12-11)

**Inputs**
- RTL: HEAD 8a09b13, resynthesised. It has all four timing-family fixes:
  - 39a3716 (CAVLC);
  - 40170b9 (`s2_inv`);
  - 53199ae (`s1_intra`, with A1);
  - 5122988 (`s2_ldc`, A2).
- Harness: `rst` and `start` registered.
- Binary: the old openXC7 one, `pynq/opt/bin/nextpnr-himbaechel.orig`
  (sha256 `a982ec4a…`).
- Options:
  - `--freq 91`, with a 10.989 ns XDC (`pnr.sh` `FREQ=91` writes
    `clock.xdc`, since the XDC's `create_clock` overrides `--freq`);
  - **`--placer-heap-beta 0.5`** (the default is 0.9). HeAP's density model
    counts 5LUT and 6LUT bels, so 0.9 packs regions to 90–100 % of their
    LUT sites; 0.5 is about one cell per LUT position;
  - seed 1, place-metrics on.
- Run conditions: no memory guard, nice 19. Output is in
  `build/h264/pnr_core_r4/`.

**Synthesis** (327 s, 994 MB):

| LUT1–6 | INV | FF | CARRY4 | RAM32M | RAM64M | RAM128X1S | SRL16E | BRAM | DSP |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 27,035 | 448 | 21,906 | 2,857 | 329 (run 2: 659) | 1 (45) | 65 | 48 | 54 RAMB36 + 5 RAMB18 (run 2: 47 + 2) | 25 |

**Packing:** 46,374 `SLICE_LUTX` cells (87 % in nextpnr's cell count; run 2:
49,968). The placed LUT-site count is not available yet: the run has not
written the design.

**Placement**
- HeAP took 1,101 s, of which 1,050 s strict legalisation (run 2:
  1,281 s). Annealing took 374 s.
- **Post-placement estimate: 69.51 MHz.** Run 2 was 57.65 MHz and run 3
  52.94 MHz. Against the step's clock lines:
  - the 72 MHz pass line (1deb55b): short by ~0.5 ns;
  - 91 MHz: worst slack −3.40 ns;
  - 100 MHz: worst slack about −4.4 ns.
- Failing connections at 91 MHz: **3,453** (run 2 at 100 MHz: 23,462).
  - 911 are worse than −1.1 ns (the 83 MHz line);
  - 277 are worse than −2.2 ns (76 MHz);
  - 32 are worse than −3.3 ns (70 MHz);
  - none are worse than −4.4 ns.
- 200 worst paths:
  - mean detour ratio **7.0** (run 2: 15.0);
  - mean start-to-end distance 69 tiles (run 2: 27);
  - routing ~63 % of the delay.
  
  The paths are now long rather than meandering: the critical logic is
  spread over the die.

**Routing (router2), overused wires against run 2:**

| iteration | 1 | 2 |
|---|---:|---:|
| run 2 | 69,465 | 24,126 |
| run 4 | 72,014 | 31,878 |

Iterations took ~5–10 min each on the loaded VM.

**Re-run on another machine (user, 2026-12-11): routing diverged.**
- The VM run (PID 713947, paused at router iteration 2) was handed off as
  `build/handoff/run4.tgz` (README inside). The user re-ran it on another
  machine and stopped it at router iteration 15. Log:
  `build/h264/pnr_core_r4/remote/pnr.log` (not in git).
- The placement reproduced exactly: the same checksum and 69.51 MHz. HeAP
  took 697 s and SA 217 s there (VM: 1,101 s and 374 s).
- Router2 overuse fell to a floor of **14,302 at iteration 5**, then rose
  every iteration while total wire use rose ~7k per iteration:

  | iteration | 1 | 2 | 3 | 4 | **5** | 6 | 8 | 10 | 12 | 15 |
  |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
  | run 4 overused | 72,014 | 31,878 | 18,936 | 15,097 | **14,302** | 14,885 | 17,137 | 20,561 | 24,486 | 30,276 |
  | run 4 wires (k) | 1,173 | 1,230 | 1,253 | 1,266 | 1,275 | 1,283 | 1,297 | 1,310 | 1,323 | 1,344 |
  | run 2 overused | 69,465 | 24,126 | 9,913 | 5,436 | 3,632 | 2,624 | 1,856 | 1,562 | 1,385 | 1,362 (floor) |
  | run 2 wires (k) | 1,219 | 1,266 | 1,280 | 1,287 | 1,290 | 1,293 | 1,296 | 1,299 | 1,301 | 1,304 |

  Run 4 starts with fewer wires than run 2 and better timing, but its
  floor is ~10× higher and comes 10 iterations earlier. No routed result,
  no placed JSON, no router heatmap.
- Worst-path start points (place-metrics, 200 paths): 64 start at one
  `s1_intra.v` register (the always block at lines 611–719), 59 + 28 + 14
  at three other unnamed flip-flops, and 32, including 23 of the top 27,
  at `core.u_ip.kpar.0.2`. That cell is a BRAM slice of `s2_ipred`'s 32 × 96
  `kpar` table, read without an output register. They run 16 hops,
  ~270–300 tiles of wire for an 8–15 tile span, with 7 direction
  reversals. Worst slack −3.47 ns at 91 MHz (69.15 MHz).
- The diagnosis and the closure plan follow below.

#### Diagnosis (2026-12-11)
- **Mechanism (router2 source, the same in `.orig` and the fork).**
  - The present-congestion weight grows by 2.0 every iteration with no
    cap.
  - A net that stays overused gets its bounding box grown by one tile per
    side every third failure, without limit.
  - Congestion costs are scaled by `max(0.05, 1 − crit²)`, so critical
    arcs largely ignore congestion.
  - When a region needs more wires than it has, negotiation cannot clear
    it. The rising costs push the other nets onto longer detours (the
    wire count rises), and the detours create new overuse.
  - openXC7's own comment in `router2.cc` describes this regime. It added
    `--router2-bb-expand-max`, `--router2-cong-mult` (growth per
    iteration), `--router2-bb-budget` and `--router2-smooth-*` against it.
    Run 4 used none of them.
- **Root cause: demand exceeds local supply** in part of the placement.
  Candidates, unmeasured for run 4:
  1. **Utilisation and pin demand.**
     - 46,374 `SLICE_LUTX` cells (87 % of nextpnr's count). 16,349 of
       them are LUT1s that the packer created as carry feed-throughs:
       yosys emitted 1 LUT1.
     - Run 3's heatmap put 42 % of overuse on LUT input pins.
  2. **Heap beta 0.5 changed the placement's shape.** The critical logic
     spread over the die: the worst paths' start-to-end distance is 69
     tiles (run 2: 27). The placed LUT density was not measured.
  3. **More block RAM.** 54 RAMB36 + 5 RAMB18 (run 2: 47 + 2). The
     BRAM-column interconnect is pin-dense, and run 3 showed vertical
     wires 3–14× more overused than horizontal ones.
  4. **Timing pressure.** The 91 MHz constraint against a 69.5 MHz
     placement leaves 3,453 failing arcs whose congestion cost is
     discounted.

  Which of these dominates needs a router heatmap at the floor
  (iteration 5) and a placed JSON for LUT density.
- **Phase 7 consequence.**
  - The core alone is 46,374 cells; `hdmi_capture_top` is 17,553. Together
    that is ~64k cells against nextpnr's 53,200 limit, so the stock tool
    refuses the combined design before placing it.
  - T1 (site counting) is therefore a prerequisite for Phase 7, and the
    combined design is denser than the core alone. Closure has to be
    shown on the combined design, not only on the core.
  - Update (closure plan step 4, 2026-12-11): T1 is done (fork
    `dce200b`). The stock tool did not in fact refuse by count on an
    xc7z020: it has no LUT check for a whole-die part, the >100 % was the
    utilisation line only. Measured on a combined draft top (pack only):
    49,968 cells with the fork, LUT positions between 28,199 (53 %, lower
    bound) and 46,719 (87.8 %, `lut_sites.py`), the core ~70 % of it.
    Details: docs/phases/07-results.md, "Area: combined design".

### Hand-off runs cp12 / cp12f (closure plan steps 1 and 2) (2026-12-11)

Packages from `rtl/h264/eval/handoff/make_package.sh`, run by the user on a
faster host (≥ 4 cores, 32 GB). The netlist is run 4's, with the `.orig`
binary and `--placer-heap-beta 0.5`.

**cp12 (routed from a reloaded placement; the user stopped it early): not
comparable with run 4.**
- The placement reproduced run 4's exactly.
- With `--no-pack --no-place` the xilinx uarch never runs `prePlace`, so
  the measured delay matrix is never built and router2's A* uses the
  fallback formula.
- Iteration 1 reached 98,726 overused wires, against 72,014 for the same
  placement routed in one run.

| variant | router | lowest overuse (iteration) | last |
|---|---|---:|---:|
| A | default | 24,736 (5) | 24,883 (6) |
| B | cong-mult 0.5, bb-expand-max 3 | 30,399 (5) | still falling |
| C | cong-mult 1.0, bb-expand-max 3 | 22,002 (6) | still falling |
| D | as B, 75 MHz | identical to B through iteration 5 | |

`FLOW=full` (each variant runs pack, place and route) is now the default:
package cp12f, c9c228b. The table only says that the bounded variants were
still falling where the default had turned. D matching B wire for wire
shows the clock override changed nothing in reload mode.

**Where the overuse sits (variant A, iteration 5, 24,736 wires).**
- It is local wiring: SINGLE 26 %, DOUBLE 25 %, PINFEED + LUTINPUT 32 %,
  BENTQUAD 7 %. Long wires (V/HLONG, H/VQUAD) are under 5 %.
- It is not the BRAM buses or long nets. It is pin access and short-wire
  demand inside the densest block, x ≈ 40–70, y ≈ 32–104 (8×8 bins). The
  router can permute LUT pins, so the LUT-pin overuse is contention, not
  a hard conflict.

**Run 4's placement density** (`lut_density.py` on cp12's `placed.json`):
- 30,250 of 53,200 LUT positions (56.9 %).
- Almost every 8×8 bin from y = 8 to 112 is at 90–100 %.
- The PL below y ≈ 120 is nearly empty, as in run 2.

So `--placer-heap-beta 0.5` packs the occupied area to full positions. It
does not spread into the empty strip. That is the main driver of the
overuse floor: the candidate-1/2 picture in the diagnosis, now measured.
The next package (cp13: run 5 netlist, `--placer-heap-beta` 0.5 / 0.45 /
0.4 crossed with two router settings) tests this directly.

### Hand-off run cp12f (full flow per variant; stopped by the user) (2026-12-11)

Run 4's netlist, the `.orig` binary, `--placer-heap-beta 0.5`, each variant
running pack, place and route. The user stopped it after about 70 min of
routing. Logs: `build/handoff/cp13/cp12f_results/`.
- The placement reproduced run 4's (place-metrics line identical).
- Variant A reproduced run 4's router curve wire for wire, through
  iteration 6.

Overused wires per router2 iteration:

| iteration | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| A default (= run 4) | 72,014 | 31,878 | 18,936 | 15,097 | **14,302** | 14,885 | | | | | |
| B cong-mult 0.5, bb-expand-max 3 | 72,014 | 50,100 | 34,623 | 25,367 | 19,200 | 15,415 | 13,613 | 12,185 | **11,663** | 11,778 | |
| C cong-mult 1.0, bb-expand-max 3 | 72,014 | 40,272 | 25,183 | 17,685 | 14,283 | 13,082 | **12,903** | 13,350 | 13,940 | 14,724 | 16,148 |
| E cong-mult 0.5, bb-budget | 73,176 | 46,887 | (started late, stopped) | | | | | | | | |

- **Bounded router settings lower the floor but don't converge.** The best
  was B (cong-mult 0.5): 11,663, 18 % below the default's floor, and
  flattening at iteration 10. C turned back up after iteration 7, as the
  default did after 5. A floor of ~12k overused wires on any settings
  says the placement needs more wires than the region has: the
  capacity problem of the diagnosis, now confirmed against the router
  options.
- **The clock target changes nothing while timing fails.** D (75 MHz)
  placed and routed wire for wire like B (91 MHz): same post-placement
  checksums, same router curve, same 69.51 MHz. Only the slack changed
  (−1.128 against −3.472 ns). With negative slack everywhere, nextpnr's
  criticality is relative to the worst slack, so a lower target doesn't
  give the router more freedom. Relaxing the clock would only help once
  the design meets it.
- Consequence: closure comes from density (area cuts, placement spread),
  not from router or clock settings. The next package (cp14) is the
  combined design after the area cuts, with B's router settings and a
  `--placer-heap-beta` sweep.

### Timing fixes for run 5 (closure plan step 3) (2026-12-11)

RTL fixes for the start points and high-fanout nets of run 4 (above), with
no placement or routing. The target is ≥ ~72 MHz routed in the combined
Phase 7 design (constraint 91 MHz). Depth is yosys `ltp` on the module
alone (`sim/h264/tools/r3b/synth.sh`), a proxy only. "Cone" is the `ltp` of
the forward logic cone of one register, after the same synthesis
(`select w:<reg> %co*`). Before = HEAD 24facf6.

- **Family A, `s2_ipred` `kpar`** (7a61e53). 32 paths, including 23 of
  the top 27, worst −3.47 ns.
  - `kpar` (32 × 96) moves from BRAM to LUT-RAM. The read is asynchronous
    and `kq` is in flip-flops with the same `p0_load` enable, so the
    cycle is the same and nothing is added to the loop (L = 19).
  - Each word also stores the sum of its 4 top samples (106 bit). When a
    block's top row comes from `kpar`, P0's DC top sum is `kq[105:96]`,
    not a 4-input adder behind `kq`. The sum is the same, so this is exact.
  - `lt` (`lseq[0]`) selects the context that every MB-record register
    loads into. It now has four copies, one per register group, and
    `kpar`'s write address has its own copy of `lseq[1:0]` (6f84eac). Each
    copy counts on its own feedback, so yosys keeps it. In the run 5
    netlist, `lseq[0]` drives 10 sinks (run 4: 33 cells, ~1,550 pins).
  - Depth: `kq` cone 13 → **10**, with no BRAM clock-to-out in front.
    The module is 14 → 14 (the longest path is elsewhere).
  - Area: LUT 3,316 → 3,316; FF 1,623 → 1,735; RAM32M 78 → 96 (+72
    LUT-eq); RAMB18 4 → 1 (−1.5 BRAM36).
- **Family B, `s1_intra` and `h264_coefbuf`** (398d27e).
  - Three start points in run 4:
    - `loc`: 64 paths, −2.53 ns, into the DC units' `hd`;
    - the coefbuf pop counter `ir`: 59 paths, −1.80 ns, through
      `mi_ready` → `m_ready` → `mb_start` into S1's context-read and PAR
      registers;
    - `db`: 14 paths, −1.36 ns, into `dbm` / `dbc`.
  - DC units: the left sums read `hl_d`, which is `hl` as in every pass
    except I16 H. Their result is used only before an I4x4 DC pass, so
    `loc` is no longer in front of the sum tree and `dc4`; it is only at
    `hd`'s final select.
  - Decision: `nb` (`db + 1` in DEC, else 0) is a register set with `db`.
  - `mb_start`:
    - the last-MB compares are registered (`x_last`, `y_last`); `cx` and
      `cy` change at least 40 cycles before M_OUT uses them;
    - the context-read FSM no longer gates on `mb_start`, since an MB
      starts only in X_DONE. `top` / `ctop` / `tl` load without it.
  - `h264_coefbuf`:
    - `mi_ready` is a register: `(iw − ir) != 8` of the next pointers;
    - two copies of `ir` read the record fields (`ir_f`) and the
      TotalCoeff store (`ir_t`).

    `r_slot[0]` drops from 332 to 15 sinks in the run 5 netlist.
  - Depth:
    - `s1_intra` 17 → **14**, with the `db` cone 17 → 11. The `loc` cone
      stays 14: its longest path is now the plane lanes (`ps_*` → `pacc`),
      not `hd`;
    - `h264_coefbuf` 11 → **9**.
  - Area:
    - `s1_intra`: LUT 5,071 → 4,994, FF 4,861 → 4,871;
    - `h264_coefbuf`: LUT 1,043 → 745, FF 831 → 837.
  - S1 equivalence: records, costs and per-mode SADs are identical to
    HEAD (`s1_eq_tb`, 40 frames, 225 MBs).
- **Family C, fanout copies** (6f84eac).
  - `p_refwin` write stage 2 (`w2_a` / `w2_d` spanned 244 tiles): one copy
    of {address, data} per BRAM group, i.e. per luma row bank j (3 banks,
    6 BRAM36) and per chroma component (6 BRAM36). Each bank has a
    registered write enable decoded in stage 1. The cycle and the writes
    are the same.
  - `p_refwin` stage 5: {`l5_m`, `l5_y2`} has one copy per output row.
    Only the varying bits are copied (EVEN: `l5_y2[0]` = 0), because
    yosys cannot see a constant through an FDRE.
  - Copies use `p_refwin_rep`:
    - FDRE primitives under `SYNTHESIS`, because yosys merges identical
      inferred flip-flops (`keep` does not stop `opt_merge`, checked);
    - plain registers in simulation.

    `pnr.sh` now reads the Xilinx cell library before `hierarchy -check`.
    The run 5 netlist keeps 446 + 12 FDRE copies (4 unused luma address
    MSBs removed).
  - `s2_ldc`: `hcol`, `hrow` and `rnd` are registers set from the next
    state `st_n`. The FSM's transitions moved into a combinational block.
  - Depth: `p_refwin` 12 → 12; `s2_ldc` 12 → **11**.
  - Area:
    - `p_refwin`: LUT 3,164 → 3,178, FF 2,991 → 3,384;
    - `s2_ldc`: LUT 809 → 821, FF 936 → 939.
- **Tried and not kept:**
  - `h264_cavlc` V → S grouping. `v_l1` was the start of 28 paths,
    −1.94 ns; the V → S cone is 10 levels.
    - Moving the length sums into U → V cut V → S to 8, but raised U → V
      from 6 to 9–10, through `lvl_code`'s shift and add.
    - Shifting `(c << la | a) << lb` instead of `c << (la + lb)` made
      V → S 14.

    No variant lowered the stage maximum, so `h264_cavlc` is unchanged.
  - Copies of `p_refwin`'s `l4_s`, one per row bank (897 LUT inputs),
    cost +255 LUTs in yosys and were dropped.
- **Not done: LUT-RAM address buses.**
  - The nets: `ly_tag_out[1:0]` and `s1_row[3:2]` (read and write address
    of `p_me`'s `cur`, 88 RAM32M), and `u_mc.ca[3]` (= `sl`, write address
    of `p_mc`'s Cb / Cr, 22 RAM32M).
  - A memory has one address net per port, so copies help only if the
    memory is also split into banks with their own addresses. For `cur`
    that also changes the `p_s1` / `p_me` / `p_refwin` ports and their
    bench harnesses.
  - None of these nets was a start point of the 200 worst paths in run 4.

**Checks.** Every check is on the final RTL (6f84eac):
- cocotb (`H264_BUILD_ROOT=build/h264/cocotb_cp3`): `s2_ipred` 5/5,
  `s2_xform` 6/6, `intra` 4/4, `core` 8/8, `p_refwin` 2/2, `p_s1` 2/2.
- Broken variants, all caught:
  - `s2_broken.py` 5/5;
  - `ipred_broken.py` 6/6 (including `S1_BROKEN_PM`);
  - `run_variant.py p_refwin BUG=1..4`.
- Verilator (`build/h264/vl_core_cp3`): `regress.py --quick --profile new`
  **54/54**. It ran with `--ab` against HEAD 24facf6
  (`build/h264/vl_core_cp3_base`): streams, reconstructions and FRAME
  lines (bytes, cycles) are identical in every case.

Cycles/MB (before = 24facf6):

| | before | after |
|---|---:|---:|
| `s2_ipred` t5 I4x4 / I16 (steady) | 116.1 / 138.7 | 116.1 / 138.7 |
| `s2_xform` t6 P (random / wavefront) | 128.9 / 109.8 | 128.9 / 109.8 |
| 1080p crowd_run QP 6, IDR (1,751 bits/MB) | 160.8 | 160.8 |
| 1080p crowd_run QP 12, IDR (1,298 bits/MB) | 137.1 | 137.1 |

No latency changed; L = 19. Bytes and reconstruction are identical.

**Netlist for P&R run 5:** `build/h264/pnr_core_r5/top.json` (`TOP=core
REV=HEAD FREQ=91 STAGE=synth`, rtl/h264 at 6f84eac; 347 s, 1,099 MB).

| | LUT1–6 | INV | FF | CARRY4 | RAM32M | RAM64M | RAM128X1S | SRL16E | BRAM | DSP |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| run 4 | 27,035 | 448 | 21,906 | 2,857 | 329 | 1 | 65 | 48 | 54 RAMB36 + 5 RAMB18 | 25 |
| run 5 | 27,152 | 444 | 22,430 | 2,865 | 347 | 1 | 65 | 48 | 54 RAMB36 + 2 RAMB18 | 25 |

**Combined design** (`rtl/top/area.sh`, `OUT=build/mode_a_draft_cp3`,
fork binary only, pack only). Before = 07-results.md "Area: combined
design", whose rtl/h264 (b610d7d) is the same as 24facf6:

| | before | run 5 RTL (6f84eac) |
|---|---:|---:|
| SLICE_LUTX cells | 49,968 | 49,718 |
| T1 lower bound on LUT positions | 28,199 (53 %) | 28,001 (52 %) |
| `lut_sites.py` upper bound | 46,719 (87.8 %) | **46,395 (87.2 %)** |
| carry DIs on the bypass pin | 13,544 | 13,594 |
| FF | 34,839 | 35,363 |
| CARRY4 | 4,008 | 4,017 |
| BRAM | 58 RAMB36 + 6 RAMB18 | 58 RAMB36 + 3 RAMB18 |

The fixes cost no LUT positions: −324 on the upper bound, mostly
`h264_coefbuf`. Next: P&R run 5 on `build/h264/pnr_core_r5/top.json`,
then the combined design.

### Open

- Fmax ≥ 100 MHz: **not met** (post-placement estimate 57.65 MHz; routing
  did not converge). Needs fixes 1–4 above and a routable placement.
- ≤ 50 % LUTs: **not met**. 32,214 LUT sites (60.6 %) measured after
  placement, before A1/A2.

### Timing fixes (families 1 and 4)

These are RTL fixes for families 1 and 4 of the run-2 path table, with
no P&R yet. Depth is yosys `ltp` on the module alone
(`sim/h264/tools/r3b/synth.sh`), a proxy only.
- **Family 1, `h264_cavlc` analysis stage 1** (39a3716): no latency or
  throughput change.
  - The block kind is applied at load: `lsig` is masked, and a new
    `lzero` flag marks the block's zero positions.
  - zerosLeft is `popc(lzero below j)`, clamped to 7. `popc16` is a
    gate-level adder tree, with no `+` and so no CARRY4.
  - The run is a priority select of constants. The "nonzeros above"
    count and TrailingOnes use thermometer flags.
  - `cavlc_rb` moves behind the A registers, to the run-walker load.
  - Depth 19 → 10; the longest path is now in the W/U level stage.
    CARRY4 121 → 82, LUT 2,532 → 2,623.
  - Checks: `cavlc` 3/3, `s3` 3/3 (byte-exact, incl. `highrate`).
    BUG=1..4 are all still caught.
- **Family 4, `s2_inv` reader** (40170b9):
  - The candidate set is registered (`cand_q`). The block whose row 3
    is being read is masked, the only stale case. The pick is a
    two-level tree.
  - The decision is registered before the store read (Ra). The read
    and DC substitution go into a row register, and `e`/`hr` run from
    it.
  - Bypass rows (I4x4 loop) skip Ra. Ordering, bounded wait and DC
    pairing are unchanged.
  - Depth 22 → 10; the longest path is now `rv` → `e` → `hr` from
    registers. The store becomes one RAMB36 (was 44 RAM64M), FF +186.
  - Latency: **L 18 → 19** (bypass +1); store-path blocks +3.
  - Checks: `s2_xform` 6/6, `s2_ipred` 5/5, `intra` 4/4, `core` 8/8.
    `s2_broken.py` 5/5 and `ipred_broken.py` 6/6 caught. Verilator
    `regress.py --quick --profile new` 54/54.

Cycles/MB (before = HEAD `s2_inv` with the rest unchanged):

| | before | after |
|---|---:|---:|
| `s2_ipred` t5 I4x4 / I16 (steady) | 112.7 / 133.7 | 116.1 / 138.7 |
| `s2_xform` t6 P (random / wavefront) | 125.5 / 107.8 | 128.9 / 109.8 |
| 1080p crowd_run QP 6, IDR (1,751 bits/MB) | 160.6 | 160.8 |
| 1080p crowd_run QP 12, IDR (1,298 bits/MB) | 136.1 | 137.1 |

The high-rate I frames that set the 1080p60 clock are bitstream-bound,
so the extra s2 latency is nearly hidden there: +0.1 % at QP 6.

## P-mode decision tuning (2026-12-11)

The P4 decision has two tuning knobs: the forced-skip threshold
`SKIP_SAD_THR` and an intra-in-P bias. The question was whether
the source-based intra estimate (D4) makes P pictures waste bits on
intra. **Answer: no.** The bias does not help; only the skip threshold
changes, from Qstep/8 to **Qstep/6**. That fixes the static picture at
no measurable cost elsewhere. Values and rationale:
[h264-pframes.md](../h264-pframes.md), "Settled here", decision 4.
Data: [data/p6b-pdec-tune/](data/p6b-pdec-tune/) (`model_sweep.jsonl`:
the model runs; `eval.jsonl`, `static.jsonl`: the RTL runs). Tools:
[sim/h264/tools/tune/](../../sim/h264/tools/tune/README.md) (`tune.py`:
model sweep over 1080p crops; `bd.py`: BD-rate and mix per setting).

**Change.** `me.SKIP_SAD_THR` and `p_pdec.v`'s `skip_thr` table:
int(256 · 0.625 · 2^(QP/6) / 6), 26 at QP 0, 537 at QP 26 (was 403),
9,654 at QP 51 (the function is now 14 bit wide).

**Selection (model, bit-exact with the RTL).**
- Content: crowd_run, old_town and minecraft, three 16×10-MB crops each
  (MB origins (0,28), (50,8), (90,48)), 6 frames (I + 5 P), QP
  20/26/32/38.
- Static: two crops of the frozen testsrc2 picture, 4 frames.
- 15 settings, ~2 min each.
- BD-rate vs the old setting, mean of the 3 clips: no forced skip +0.2 %,
  Qstep/16 +0.0 %, Qstep/6 +0.4 %, Qstep/5 +1.3 %, Qstep/4 +2.2 %,
  Qstep/3 +3.9 %, Qstep/2 +6.7 %.
- Intra penalties and bonuses, from −0.2 % (+8λ) to +1.6 % (· 0.875):
  none is worth a change.
- Qstep/6 is the smallest threshold tried that makes the static crops
  ≥ 99 % P_Skip.

**RTL check** (`eval_6b.py run`, Verilator `tb_core` built from the
change, same clips, IDR-10, 10 frames, QP 20/26/32/38; x264 rows reused
from the steps 8–9 run). 15 min of simulation. Every stream is
ffmpeg-silent with decode == recon.

BD-rate (PSNR-Y) vs x264 Baseline, IDR-10:

| clip | vs x264 (deblock on), old → new | vs x264 (deblock off), old → new | new core vs old core |
|---|---:|---:|---:|
| crowd_run | +105.0 → +105.2 % | +100.7 → +100.9 % | +0.1 % |
| old_town | +107.7 → +107.9 % | +94.6 → +94.8 % | +0.2 % |
| minecraft | +91.3 → +92.3 % | +89.0 → +89.9 % | +0.6 % |
| **mean** | **+101.3 → +101.8 %** | **+94.8 → +95.2 %** | **+0.3 %** |

P-picture mix and bits per P picture (mean of the 9 P pictures):

| clip | QP | Mb/s | PSNR-Y | P kbit | P_Skip | P16 | intra in P |
|---|---:|---|---|---|---|---|---|
| crowd_run | 20 | 148.1 → 148.1 | 40.62 → 40.62 | 4,839 → 4,839 | 0.0 → 0.0 % | 64.8 → 64.8 % | 35.2 → 35.2 % |
| crowd_run | 26 | 74.0 → 74.0 | 35.84 → 35.84 | 2,381 → 2,381 | 6.6 → 6.7 % | 72.3 → 72.4 % | 21.1 → 20.9 % |
| crowd_run | 32 | 36.1 → 36.1 | 31.70 → 31.69 | 1,137 → 1,137 | 20.8 → 20.7 % | 62.2 → 62.9 % | 17.1 → 16.4 % |
| crowd_run | 38 | 16.4 → 16.4 | 28.01 → 27.98 | 503 → 501 | 34.6 → 34.2 % | 49.6 → 51.3 % | 15.8 → 14.4 % |
| old_town | 20 | 124.7 → 124.7 | 40.80 → 40.80 | 4,089 → 4,089 | 0.0 → 0.0 % | 47.6 → 47.6 % | 52.4 → 52.4 % |
| old_town | 26 | 38.8 → 38.8 | 36.15 → 36.15 | 1,225 → 1,225 | 2.2 → 2.2 % | 64.4 → 64.4 % | 33.4 → 33.4 % |
| old_town | 32 | 12.3 → 12.3 | 33.34 → 33.33 | 361 → 360 | 44.3 → 44.9 % | 47.9 → 48.5 % | 7.8 → 6.6 % |
| old_town | 38 | 4.9 → 4.9 | 30.60 → 30.54 | 130 → 131 | 63.5 → 62.5 % | 30.3 → 32.8 % | 6.2 → 4.7 % |
| minecraft | 20 | 89.1 → 89.2 | 43.77 → 43.76 | 2,901 → 2,903 | 18.8 → 18.8 % | 30.5 → 31.5 % | 50.7 → 49.7 % |
| minecraft | 26 | 52.3 → 52.3 | 38.60 → 38.59 | 1,695 → 1,696 | 21.9 → 21.9 % | 29.1 → 30.5 % | 49.0 → 47.6 % |
| minecraft | 32 | 26.2 → 26.2 | 34.05 → 34.03 | 840 → 840 | 26.4 → 26.8 % | 28.7 → 31.2 % | 44.9 → 42.0 % |
| minecraft | 38 | 11.3 → 11.2 | 30.54 → 30.41 | 357 → 354 | 41.7 → 41.6 % | 22.2 → 27.4 % | 36.0 → 31.0 % |

Static and desktop-like content (10 frames, QP 26, IDR-10):

| source | P bits/MB old → new | P_Skip old → new | intra in P old → new | P16 old → new | largest MB interval (P), cycles, old → new |
|---|---|---|---|---|---|
| static | 1.33 → **0.08** | 97.7 → **99.9 %** (≥ 99.88 % in every P picture) | 2.3 → 0.1 % | 0.0 → 0.0 % | 221 → 198 |
| graphics | 56.2 → 56.1 | 88.1 → 88.6 % | 9.9 → 9.3 % | 2.0 → 2.2 % | 274 → 274 |

A static P picture now costs ~80 bytes instead of 1,339. About 10 MBs
per picture stay intra.

**Findings:**
- **The intra bias is not the main gap**, nor a measurable part of it.
  The new threshold moves 1–5 points of the P MBs from intra to P16 at
  QP ≥ 32, and almost nothing at QP 20–26. BD-rate vs x264 is unchanged
  within 1 point (+101.3 → +101.8 %).
  - In the model, penalising intra hard (old_town QP 20: 44 % → 10 %
    intra) did not reduce bits. The intra MBs in P pictures are MBs the
    ±2-pel search cannot predict.
  - The IDR-10 gap is the search: range, odd and sub-pel MVs, one
    partition (the step-9 levers).
- **The static-picture waste is gone.** That was the point of the
  threshold change, and it costs +0.3 % BD-rate on natural content
  (+0.4 % in the model; noise level).
- **Higher thresholds cost bits.** Qstep/4, the what-if in the static
  trace, gives +2.2 % (model), so it was not taken.

**Conformance after the change** (all on the changed RTL and model):
- cocotb `run.py core` **8/8**, including the new `t8_static`;
  `p_s1` **2/2**; `p_me` **3/3**.
- **`t8_static`** (new): the testsrc2 frame 0 crop at MBs (0..7,
  28..31), frozen, QP 26, IDR + 3 P, byte-exact as the other tests. It
  asserts `st_skip_count` ≥ 99 % on P pictures 2 and 3: 32/32 now.
  With the RTL and model from before this change (a worktree at the
  previous commit plus the new test file) it fails: 28/32 P_Skip and
  3 intra in P pictures 1–2.
- Broken variants still caught: `run_variant.py p_s1` with `DEC_BUG=1`
  (1/2 tests fail), `DEC_BUG=2` (2/2) and `MC_BUG=1` (2/2).
- `regress.py --quick --profile new --tb build/h264/vl_core_tune/tb_core`:
  **54/54**.
- 300-frame small-size runs (`tune_300f_small`, `tune_300f_small_b`):
  **4/4**. They cover graphics CIF at QP 42 and 32, and fractal QCIF at
  QP 22 and 12. The first run also included 2 single-frame 1080p cases,
  which passed.

## Area reductions A1 / A2 (2026-12-11)

**User decisions (2026-12-11)** on the area options of "Steps 8–9"
(table "Area options"):
- **A1: yes.** Large LUT-RAM buffers into BRAM with registered outputs,
  where size and access pattern fit; small or multi-ported arrays stay.
- **A2: yes, "assuming there's adequate cycle headroom for I16
  macroblocks".** A 4-wide luma DC Hadamard in `s2_ldc`; stop if any
  measured 1080p frame of the steps 8–9 data would cross 204 cycles/MB.
- **A3: no.** The two chroma DC units stay.
- **A4, A5, A6: no** (too risky, or they break the 1080p60 headroom).

No P&R and no soak runs (another task owns nextpnr). Area: yosys
`synth_xilinx -flatten` per block with `sim/h264/tools/r3b/synth.sh`,
same counting as step 8 (LUT-RAM in LUT-equivalents, BRAM18 = 0.5).
"Before" is the step-8 table, except `p_s1`, re-run at b492dab
(`p_pdec` changed since). Data: [data/p6b-area-a1a2/](data/p6b-area-a1a2/).

### A1: buffers into BRAM

| buffer | was | now | read |
|---|---|---|---|
| `s2_ipred` per-MB top row + plane column terms (`ktop`, `kctop`, `klcb`, `kccb`: 132 RAM32M) | 2 contexts, written whole at context load | `kpar`, 4 MB slots (seq mod 4) × 8 words × 96 bit, 1.5 BRAM36; written one word per step by the MB setup (steps 11–18, one step more: 19 instead of 18), slot never one of the two issuing MBs | registered, addressed by the picker with `p0_load`; the BRAM output stands in for the P0 registers (top row, `p0_cb`), so no cycle is added to the loop |
| `s1_intra` source store (`sm0..3`: 88 RAM32M) | 4 lanes × 8 × 128 bit, 512-bit registered read per window | `sm`, 32 × 128 bit, 2 BRAM36 | one row per cycle into `sgn` (prefetch of the next window's row group, read back during LOAD for group 0); `sg <= sgn` at the window start as before. Cycle-identical |
| `p_mc` luma prediction buffer (`bk[0..3].m`: 88 RAM32M + a 4:1 read mux) | 4 row banks, a 4-row result written in one cycle | `lm`, 32 × 128 bit, 2 BRAM36; luma reads issued every 4 cycles (k = 0, 4, 8, 12), row 0 written on arrival, rows 1–3 from a 384-bit staging register | registered (as before), then the luma / chroma select. `done` timing unchanged (24 cycles) |
| core S1 row FIFO (`s1f`: 22 RAM32M) | asynchronous read | 32 × 128 bit, 2 BRAM36, first-word-fall-through: head row read (registered) as soon as it is there; capacity counted to the pop pointer (still 32 rows) | +1 cycle from row written to row visible to S1 |
| `s2_ipred` source buffer (`sbuf`) | already a BRAM18 (registered read); the comments said LUT-RAM | `ram_style = "block"` made explicit | — |

**Kept in LUT-RAM, and why:**
- `p_me` `cur` (16 × 128, 88 RAM32M): read 4 rows (512 bit) every
  cycle; in BRAM that is 8 BRAM36 holding 4 rows each.
- `s2_ipred` edge registers `R` (48 RAM32M, quad-port, ~10 asynchronous
  reads in the picker and the MB-parameter units) and `B`: inside the
  I4x4 loop; a BRAM read would add a cycle to L.
- `s2_ipred` small per-context arrays (`kcs`, `kmodes`, `kct7`, `kt15`,
  `kst`, `kqp`, `own`, `tab_y`, ~30 RAM32M in all): asynchronous reads
  by the picker / parameter units, a few words each.
- `p_mc` Cb / Cr (16 × 64, 22 RAM32M): 2 BRAM36 for 88 LUT-eq, and
  written in the same cycles as the luma rows.
- Core `s1a_cbl/cbh` (8 × 32, 12 RAM32M), `s1_intra` `mctx` (9
  RAM128X1S), `s2_xform`'s FIFOs (not in A1's scope).

**Area, A1 blocks** (logic LUT / LUT-RAM LUT-eq / FF / BRAM36 / depth):

| block | before | after | LUT-eq Δ |
|---|---|---|---:|
| `s2_ipred` | 3,332 / 840 / 2,198 / 0.5 / 14 | 3,316 / 312 / 1,623 / 2.0 / 14 | −544 |
| `s1_intra` (incl. its SAD unit), A1 only | 4,853 / 376 / 4,293 / 0 / 21 | 4,815 / 24 / 4,808 / 2 / 20 | −390 |
| `s1_intra`, A1 + decision-recurrence fix (below) | 4,853 / 376 / 4,293 / 0 / 21 | 5,071 / 24 / 4,861 / 2 / **17** | −134 |
| `p_s1` | 2,159 / 820 / 2,465 / 4.5 / 13 | 2,140 / 468 / 2,854 / 6.5 / 13 | −371 |
| `h264_core` glue | 369 / 136 / 658 / 2 / – | 360 / 48 / 660 / 4 / – | −97 |
| **A1 total** (with the fix) | 10,713 / 2,172 / 9,614 / 7 | 10,887 / 852 / 9,998 / 14.5 | **−1,146** |

- **A1: −1,402 LUT-eq** (−82 logic, −1,320 LUT-RAM) for **+7.5 BRAM36**
  and +331 FF (the staging / prefetch registers); −1,146 with the timing
  fix below. Short of the ~2.1k estimate: `p_me`'s `cur` (352 LUT-eq)
  and `R` (192) stay, see above.
- A first `s1_intra` version wrote the prefetch register through an
  indexed part-select and from two sources (input and BRAM): +482 logic
  LUTs. One source and explicit per-row enables fixed it.
- No depth increase (ltp): equal or lower everywhere.

**Timing fix folded in (D9; P&R run 2 "Critical paths", family 2):**
`s1_intra`'s I4x4 decision was a block-to-block recurrence `chm` →
neighbour modes → `pm` → `SAD + λ(pm)` (17-bit add) → two compares →
`chm` (−5.66 ns at 100 MHz). The choice of a block depends on earlier
blocks only through `pm` ∈ {0, 1, 2}, so the block's best mode and cost
for each `pm` are now computed one cycle ahead (`dbm` / `dbc`, 6 adders
and 3 compare pairs) and the loop is the neighbour mux plus a 3:1
select. No cycle added. Bit-exact: `s1_eq_tb.v` (40 frames, QP 0–51,
random gaps) gives identical records, costs and per-mode SADs for the
working tree and HEAD fa73f14 (225 MBs); `s1_eq.sh`'s default base
`4e22ae0` no longer elaborates with the testbench (it predates the
`mb_cost*` / `mb_inter` ports). yosys depth `s1_intra` 21 → **17**, at
+256 logic LUT, +53 FF.

**Cycles (A1 alone): unchanged.** L = 18 (`s2_xform` 15 + 3);
`s2_ipred` bench I4x4 112.7, I16 125.6 cycles/MB; `intra` bench 113.2
(I4x4) / 135.3 (I16-heavy) S1 records; `p_s1` 113.1 cycles per P MB;
1080p frame 0 at QP 12 / 28 (crowd_run 135.6 / 122.7, old_town 135.3 /
122.2, minecraft 131.1 / 127.8): identical cycles and bytes. The core
bench's small pictures with random gaps move by a few cycles either way
(the S1 FIFO's extra cycle shifts the input timing); bytes identical.

**Verification (A1):** cocotb `s2_ipred` 5/5, `intra` 4/4, `p_s1` 2/2,
`core` 8/8; `ipred_broken.py` 6/6 variants caught (incl. `S1_BROKEN_PM`);
`run_variant.py p_s1 MC_BUG=1` fails 2/2 (caught); Verilator
(`build/h264/vl_core_area_a1`) `regress.py --quick --profile new`
**54/54**, 300-frame small-size runs (graphics CIF QP 32, fractal QCIF
QP 12) **2/2**, the six 1080p frames conformant (ffmpeg silent, decode
== recon). The final `s1_intra` (explicit row enables, recurrence fix)
was re-checked with `intra`, `core`, the `PM` variant and the Verilator
runs of the A1 + A2 build below.

### A2: 4-wide luma DC Hadamard (`s2_ldc`)

- **Was:** two 4-point butterflies whose 8 operands were picked from the
  16 matrix registers by index (16:1 muxes), 4 cycles per 2-D Hadamard.
- **Now:** one butterfly on fixed operands, column 0 (column pass) or
  row 0 (row pass). The matrix shifts one column left / one row up per
  cycle and the butterfly output enters as the last column / row, so
  each pass is 4 cycles and every vector ends up in place: **8 cycles
  per Hadamard** (+4), twice per I16 set (forward, inverse): **+8 cycles
  of I16 DC latency**. The Q / D transactions send row 0 and rotate the
  rows; the level rows from the quantiser (in row order) shift in as
  row 3. Same arithmetic, bit-exact.

**Headroom check first (the user's condition):**
- Bench: `s2_ipred` I16 **125.6 → 133.7** cycles/MB (steady), I4x4
  112.7 unchanged; `s2_xform` I16 wavefront order 136.6 → 145.3, random
  order 177.2 → 180.9; I4x4 and P unchanged; **L = 18 unchanged** (15 in
  `s2_xform`). `intra` bench, I16-heavy: S1 records every 135.3 → 143.1
  cycles.
- 1080p, Verilator (`build/h264/vl_core_area`), every frame
  conformant, bytes identical to the step-8/9 data:

| frames (steps 8–9 data) | before | A1 + A2 |
|---|---|---|
| the four closest to 204 (vhs_old_town QP 4, I / P) | 194.4 / 195.5 | 194.4 / 195.5 |
| noisy QP 4 (already over 204, ~670 Mb/s) | 205.8 / 206.7 | 205.8 / 206.7 |
| vhs_old_town QP 12, noisy QP 12, crowd_run QP 4 (I / P) | 171.4 / 172.1, 180.0 / 181.0, 169.6 / 168.1 | unchanged |
| noisy QP 20 (I / P) | 145.2 / 146.0 | 145.3 / 146.0 |
| crowd_run QP 12, old_town QP 12 (I / P) | 135.6 / 133.6, 135.3 / 132.5 | 136.1 / 134.1, 137.8 / 135.0 |
| all-intra QP 38, 3 frames: crowd_run, old_town, minecraft (worst frame) | 126.8, 126.5, 135.1 | 129.9, 130.9, 138.7 |
| all-intra QP 20 (worst frame) | 121.3, 122.2, 125.3 | 122.3, 125.4, 127.5 |
| static (graphics frame 0) QP 26, I | 125.3 | 133.2 |
| frame 0 QP 12 / 28: crowd_run, old_town, minecraft | 135.6 / 122.7, 135.3 / 122.2, 131.1 / 127.8 | 136.1 / 124.4, 137.8 / 125.8, 133.0 / 130.5 |

- **No frame crosses 204.** The frames near 204 are bitstream-bound
  (S3) and do not move; I16-rich frames gain 1–8 cycles/MB, the worst
  at ≤ 1,100 bits/MB is now 138.7 (was 135.1). The steps-8/9 statement
  "≤ 204 up to ~2,400 bits/MB" stands.

**Area:** `s2_ldc` alone 1,276 → **809** logic LUT (−467), FF 937 →
936, depth 14 → 12. `s2_xform` (flat, with `s2_ldc`) 6,105 → **5,473**
logic LUT (−632, more than the unit alone: the old index muxes also
cost logic at the boundary), FF 3,081 → 3,080, LUT-RAM 486 unchanged,
depth 48 unchanged (the `s2_quant` path).

**Verification (A2):** cocotb `s2_xform` 6/6, `s2_ipred` 5/5, `intra`
4/4, `core` 8/8, `p_s1` 2/2; `s2_broken.py` 5/5 variants caught. On
the final RTL (A1 commit + A2, built from a clean snapshot: the working
tree also held another task's uncommitted `h264_cavlc.v` / `s2_inv.v`
edits), Verilator `build/h264/vl_core_area`: `regress.py --quick
--profile new` **54/54**, 300-frame small-size runs **2/2**, 1080p frame
0 runs and the headroom frames above conformant (ffmpeg silent, decode
== recon) with the cycles in the table. The `intra` and `core` benches
were re-run on the final `s1_intra` (4/4, 8/8; `S1_BROKEN_PM` caught).

### A1 + A2: the core (per-block sums, as in step 8)

| | logic LUT | LUT-RAM (LUT-eq) | LUT + LUT-RAM | FF | BRAM36 | DSP |
|---|---:|---:|---:|---:|---:|---:|
| step 8 | 27,904 | 3,012 | 30,916 (58.1 %) | 20,625 | 48 | 25 |
| A1 + A2 (+ the `s1_intra` recurrence fix) | **27,450** (51.6 %) | **1,692** | **29,142** (54.8 %) | 21,009 | **55.5** | 25 |
| Δ | −454 | −1,320 | **−1,774** | +384 | +7.5 | 0 |

Without the recurrence fix (A1 + A2 alone): 27,194 + 1,692 = 28,886
(−2,030).

Still over the ~50 % target in yosys LUTs; the P&R LUT-site count
decides (step 8 item stays open). L = 18; cycles/MB unchanged except
I16 MBs (+8 in S2). Depth proxy: `s2_ldc` 14 → 12 (the 16:1 operand
muxes of P&R family 3 are gone), `s1_intra` 21 → 17, `s2_ipred` 14,
`p_s1` 13, `s2_xform` 48 (unchanged, `s2_quant`).
