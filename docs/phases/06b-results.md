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
