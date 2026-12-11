# Mode A H.264 core: architecture specification (Phase 6b, A2)

**Status: proposal for review (2026-12-11).** Nothing here is built yet.
Settled inputs: PLAN.md §13 (decision 2026-12-09) and the design decisions
of [phases/06b-hardh264-extensions.md](phases/06b-hardh264-extensions.md).
Measured input: the old core's cycle profile,
[phases/06b-results.md](phases/06b-results.md) step 3 (A1). Budget check:
the cycle model `sim/h264/cycle_model.py` (A3, §3). Choices not settled by
those documents are listed in §8 with a recommendation each; the text
below assumes the recommendation and marks it **(→ D*n*)**.

Contents: 1 overview · 2 stages and buffers · 3 cycle budget · 4 interfaces
· 5 no-deadlock design · 6 resources · 7 verification · 8 open decisions.

## 1. Overview

One clock (`clk`, 100 MHz target), one slice per frame, 1080p30 =
8,160 MBs per frame → **408 cycles/MB**, target **≤ 370 worst case up to
1,100 bits/MB**. Samples move 4 per cycle (one 4-sample row of a 4×4
block), coefficients 4 per cycle.

The core is a pipeline of three MB-granular stages, each working on a
different macroblock, joined by buffers with explicit valid/ready:

| Stage | Works on | What | Rate-limiting part |
|---|---|---|---|
| **S1 analysis** | MB *n* | intra mode costs (on source pixels), ME, mode decision, MC prediction fetch | MB-serial: needs MB *n*−1's decision (MV predictor) |
| **S2 transform loop** | MB *n*−1 | prediction from reconstructed neighbours, forward transform, quantise, dequantise, inverse, reconstruction | I4x4 dependencies between 4×4 blocks |
| **S3 bitstream** | MB *n*−2 … *n*−5 | MB header, CAVLC, packer, emulation prevention, NAL out | tokens per MB (≈ bits/MB) |

S3 is decoupled from S2 by a coefficient buffer of several MBs (§2), so
bursts of dense MBs are averaged instead of stalling the loop (the A1
back-pressure finding).

```
                        per-frame control (PS regs: QP, IDR, frame_num, idr_pic_id, start/done, status)
                                                   │
 pixel in (MB order,          ┌────────────────────┴─────────────────────────────────────────────┐
 4 px/beat, v/r) ──► MB input │ scheduler: MB tokens S1→S2→S3, slot ownership, watchdog            │
                     buffer   └──────────────────────────────────────────────────────────────────┘
                     (4 slots)
                        │ src MB n                      src MB n-1 (4 px/cycle)
                        ▼                               ▼
  ┌──────────────────────────────┐  MB record  ┌──────────────────────────────────────────────┐
  │ S1 ANALYSIS (MB n)           │  + MC pred  │ S2 TRANSFORM LOOP (MB n-1)                     │
  │ current-MB array (16x16 regs)│ ──────────► │ wavefront issue scheduler (1 row/cycle)        │
  │ intra cost gen: I4x4 V/H/DC, │  pred buf   │ prediction: I4x4 V/H/DC, I16 V/H/DC/plane,     │
  │  I16 V/H/DC/plane, chroma x4 │  2 slots    │  chroma DC/H/V/plane, inter (pred buf)         │
  │ 64-PE SAD unit (4x16 px/cyc) │             │ fwd 4x4 ─► quant ─► dequant ─► inv 4x4 ─► recon│
  │ ME: candidates + ±2 refine   │             │      │ DC   ▲ shared quantiser (arbiter)   │      │
  │ MV predictor, P_Skip MV      │             │      └► luma DC Hadamard 4x4, chroma 2x2 DC│      │
  │ mode decision: SAD + λ·bits  │             │ neighbour edge regs ◄─────────────────────┘      │
  └───────▲──────────────▲───────┘             └──────┬─────────────────────┬─────────────────┘
          │ ref window   │ top recon row,             │ levels, TC, CBP     │ recon MB (384 B)
          │ (4 rows x 24 │ modes, MVs, nC             ▼                     ▼
  ┌───────┴──────┐  ┌────┴──────────────────┐  ┌────────────────────┐  ┌──────────────────────┐
  │ window cache │  │ neighbour context     │  │ coefficient buffer │  │ reference store IF   │
  │ luma 3 MB    │  │ store (row above:     │  │ 4 MB slots         │  │ recon write (tiled)  │
  │ rows, chroma │  │ pixels, I4x4 modes,   │  └─────────┬──────────┘  │ window refill read   │
  │ 3 MB rows    │◄─┤ MV, type, nC)         │            ▼             │ burst req/data v/r   │
  └───────▲──────┘  └───────────────────────┘  ┌────────────────────┐  └──────────┬───────────┘
          │ refill (MB-tiled bursts)           │ S3 BITSTREAM       │             │
          └────────────────────────────────────┤ sequencer + nC     │        DDR (Phase 7) /
                                               │ MB header writer   │        memory model (sim)
                                               │ CAVLC (4 coeff in, │
                                               │  1 word/cycle out) │
                                               │ packer (1 word ≤32 │
                                               │  bits/cycle), EP   │──► NAL out (32-bit v/r)
                                               └────────────────────┘
```

### Functional summary

- **Intra prediction.** I4x4 V/H/DC (the six diagonal modes are a stretch
  goal); I16x16 V/H/DC/plane; chroma DC/H/V/plane (one mode for both
  components). Mode choice is made in S1 on **source** pixels (top
  neighbours from the reconstructed row above, which is exact; left
  neighbours from the previous MB's source column) (→ D4); the
  prediction in S2 is always formed from reconstructed pixels, so the
  stream is exact whatever S1 chose.
- **Mode decision** (S1): per MB, cost = distortion + λ(QP)·estimated
  bits; I4x4 (sum of 16 per-block minima + mode bits) vs I16x16 (best of
  4) for intra; in P slices also P_16x16 (SAD at the best MV + λ·mvd
  bits) and the P_Skip candidate (SAD at the skip MV). Distortion is SAD
  in v1 (→ D3).
- **P_Skip without a second pass.** S1 chooses P_16x16 with MV = the
  P_Skip MV when that is cheapest (or forced when its SAD is below a
  QP-dependent threshold). After quantisation S3 codes the MB as P_Skip
  if CBP = 0 and MV = P_Skip MV, otherwise as P_16x16 with its mvd. The
  reconstruction is the same either way, so no re-decision is ever needed,
  and the next MB's MV predictor (which only sees MV/refIdx) is unaffected.
- **ME** (S1): candidates zero, median predictor, A, B, C, co-located
  (deduplicated, ≤ 6), then ±2 refinement around the best (8 points with
  even MVs first, 24 points later), integer pel, MV range ±32 × ±16. 64-PE
  SAD: 4 rows × 16 px per cycle, 4 cycles per 16×16 candidate. MVs whose
  reference block leaves the picture are not searched (no edge padding
  needed in v1).
- **MC** (S1): after the decision, the luma prediction is re-read from the
  window cache (4 cycles) and the chroma prediction (integer MV/2 for even
  MVs; bilinear later) from the chroma window, into the prediction buffer.
- **Transform loop** (S2): 4-wide forward 4×4, quantiser, dequantiser,
  inverse, reconstruction; luma DC 4×4 Hadamard (I16) and chroma 2×2 DC
  share the quantiser/dequantiser with the AC path through an explicit
  arbiter. Blocks are issued in **wavefront order** (→ D1), not z-order;
  the coefficient buffer is addressed by block index so S3 still reads
  them in bitstream order.
- **MV predictor + P_Skip derivation**: exactly per 8.4.1.1/8.4.1.3
  (median of A/B/C, C→D substitution, the 16×16 special cases, skip MV
  zero when A or B is unavailable or has refIdx 0 with a zero MV). It
  runs in S1 at the start of each MB with A = MB *n*−1's final decision.
- **Bitstream** (S3): MB-layer writer (mb_skip_run, mb_type for
  I4x4/I16x16/P_L0_16x16 incl. the intra offset 5 in P slices,
  prev_intra4x4_pred_mode/rem, intra_chroma_pred_mode, mvd_l0, real CBP
  `me(v)`, mb_qp_delta only where the syntax has it); slice-header writer
  (I/IDR and P, frame_num mod 16, idr_pic_id, deblocking disabled,
  slice_qp_delta); a new Verilog CAVLC engine and packer (→ D2).
- **Deblocking off** (`disable_deblocking_filter_idc = 1`), one reference
  frame, frame_num mod 16, no reordering, no MMCO.

## 2. Stages and buffers

Sizes for 1080p (120 MBs per row, 68 MB rows). BRAM counts in BRAM36
equivalents (a BRAM18 counts 0.5).

### Stages

| Stage / block | Latency / throughput | Holds | Reads | Writes |
|---|---|---|---|---|
| MB input buffer | 96 beats per MB (64 luma + 16 Cb + 16 Cr), 1 beat/cycle in | 4 MB slots × 384 B | pixel input | S1 (128 bit/cycle, one 16-px row), S2 (32 bit/cycle) |
| S1 current-MB array | loaded in 16 cycles at MB start | 16×16 luma in registers (2,048 FF) | MB input buffer | SAD unit (4 rows/cycle) |
| S1 intra cost generators | I4x4 V/H/DC 12 cycles, I16 V/H/DC 12 + plane 16, chroma 4 modes 8 | — | current-MB array, context store | SAD unit |
| S1 64-PE SAD unit | 4 rows × 16 px per cycle, 4 cycles per 16×16, pipeline ~6 | — | current-MB array, window cache aligner, intra generators | decision |
| S1 ME control + MV predictor | ≤ 6 candidates + 8 (24) refinement points | candidate list, best cost | context store (MVs of B, C, co-located), MB *n*−1 decision | SAD unit addresses |
| S1 decision + MC fetch | ~4 + 26 cycles | MB record (~250 bits) | costs | MB record FIFO, prediction buffer |
| S2 loop | 1 row issued per cycle; loop latency **L = 14** (target, §3) | neighbour edge registers (per-block right column / bottom row, MB left column) | MB input buffer (source), prediction buffer, context store (top row, top-left, top-right) | coefficient buffer, recon → context store + reference store, recon edges |
| S2 DC paths | I16 luma DC: ~12 cycles after the last luma block; chroma DC ~8 | 16 + 8 DC values; dequantised AC of the MB held until its DC is back (LUT-RAM, 24 blocks × 16 × 16 bit) | quantiser arbiter | inverse transform |
| S3 sequencer + nC | per MB: header, then blocks in standard order | left/top TotalCoeff | MB record FIFO, coefficient buffer, context store (top nC) | CAVLC, header writer |
| S3 CAVLC engine | load 4 cycles per coded 16-coefficient block (overlapped), 2 cycles to first word, then **1 word per cycle** | 2 block registers (load one, code the other) | coefficient buffer | packer |
| S3 packer + EP | 1 word (≤ 32 bits) per cycle into a 64-bit accumulator; EP on 4 bytes/cycle | — | CAVLC, header writer, slice-header writer | NAL output FIFO |

### Buffers

| Buffer | Depth / size | Memory | Writer → reader | Notes |
|---|---|---|---|---|
| MB input buffer | 4 MB slots × 384 B (luma 16 rows × 16 B, chroma 8 rows × (8+8) B) | 2 BRAM36 (4 × BRAM18 side by side, 128-bit words) | pixel input → S1 (MB *n*), S2 (MB *n*−1) | slot freed when S2 finishes reading the MB; 4 slots = fill + S1 + S2 + one spare |
| Current-MB array | 16 × 16 × 8 bit | 2,048 FF | input buffer → SAD | rows rotate (4 rows/cycle) |
| Luma window cache | 3 MB rows × 1,920 px × 16 lines = 92 KB | **24 BRAM36**: 4 row banks (line mod 4) × 3 column banks (8-px word mod 3) × 2 BRAM36 (64 bit × 1,024) | reference store refill → SAD/MC aligner | any 4 rows × 16 px at any integer offset in one cycle (read 4 × 24 px, align) |
| Chroma window cache | 3 MB rows × 2 × 960 px × 8 lines = 46 KB | **12 BRAM36** (→ D6) | refill → chroma MC | only the final MV is read (8 px/cycle) |
| Prediction buffer (P) | 2 slots × 384 B | 0.5 BRAM36 | S1 MC → S2 | slot freed at S2 end of MB |
| MB record FIFO | 4 entries × ~250 bits (type, modes, I16/chroma mode, MV, mvd, QP, CBP, TotalCoeff × 24) | LUT-RAM (~40 LUT) | S1 → S2 → S3 | S2 adds CBP and TotalCoeff |
| Coefficient buffer | **4 MB slots** × 102 words × 64 bit (4 levels of 16 bit per word: 16 × 4 luma, 4 I16 DC, 2 chroma DC, 8 × 4 chroma AC) | 1 BRAM36 (512 × 72) | S2 (by block index) → S3 (standard order) | slot freed when S3 has loaded its last block; depth vs burstiness in §3 |
| Neighbour context store | per MB of the row above: bottom recon row (16 + 2 × 8 px), 4 I4x4 modes, MV, type, 8 TotalCoeff | pixels 1 BRAM36 (3,840 B); contexts 0.5 BRAM36 | S2 (pixels), S1 (modes, MV, type), S3 (nC) → S1, S2, S3 | left-MB context in registers |
| Reference store FIFOs | refill read 4 KB, recon write 4 KB | 2 BRAM36 | IF ↔ window cache / S2 | ≥ 10 MBs each |
| NAL output FIFO | 8 KB | 2 BRAM36 | packer → NAL out | absorbs DMA latency |
| **Total** | | **≈ 45 BRAM36** (33 without the chroma window, D6) | | |

### Reference store layout and window refill

- The reference picture lives in DDR **MB-tiled** (→ D7): MB *k* at
  `base + k × 384` (256 B luma, 64 B Cb, 64 B Cr). Two buffers
  ping-pong (recon of frame *f* into one while frame *f* reads the other):
  2 × 3.13 MB.
- Recon write: one 384-B burst per MB (6 × 64 B AXI bursts on a 64-bit
  HP port).
- Window refill: while MB row *r* is coded the cache holds ref rows
  *r*−1, *r*, *r*+1. Row *r*+1 is loaded progressively into the slot that
  held *r*−2, staying ≥ 3 MBs ahead of S1 (MB *c* needs columns up to
  16*c* + 47 of row *r*+1). That is exactly one 384-B tiled MB read per
  coded MB, so each reference MB is read once per frame.

## 3. Cycle budget (A3 model)

`sim/h264/cycle_model.py` simulates the pipeline above at transaction
level: S1 as an MB-serial server, S2 as a block-level list scheduler (one
issue port, true intra dependencies with latency L, DC paths, cross-MB
dependencies of intra MBs on their left neighbour's reconstruction), the
coefficient buffer with D slots, and S3 token by token (each CAVLC word
with its real length, a FIFO to the packer, valid/ready stalls). Its
inputs are per-MB statistics parsed from real streams
(`sim/h264/mbstats.py`: every CAVLC syntax element's length, per block),
frame 0 of the 40 `*_6b` corpus runs (8 clips × QP 12–28) and the five A1
strips. P-frame and I16 MBs are synthesised from the same residual blocks
(the token load is what matters), with their own header sizes.

### 3.1 Validation: the old core through the same model

The old core's configuration (CLK2 units: A1's block periods, xbuffer
rules, h264cavlc 1 coeff/CLK2 + 3 banks, one word per CLK, h264tobytes
⌈VL/4⌉ CLK per word with READY at < 24 words, row-end drain on NEWLINE):

A1 strips (320×32, 40 MBs; the measured per-MB periods are A1's):

| strip | bits/MB | measured CLK2/MB | model CLK2/MB | model median MB period | max MB period meas / model (not at row ends) | per-MB period mean abs diff |
|---|---:|---:|---:|---:|---:|---:|
| crowd_q4 | 1690 | 1240 | 1241 | 1160 | 1348 / 1377 | 21.3 |
| crowd_q12 | 1044 | 922 | 924 | 844 | 1050 / 1043 | 3.6 |
| crowd_q24 | 312 | 868 | 866 | 844 | 843 / 844 | 1.0 |
| town_q28 | 329 | 867 | 865 | 844 | 843 / 844 | 1.0 |
| csgo_q28 | 161 | 867 | 865 | 844 | 843 / 844 | 1.0 |

1080p corpus, whole frame 0 vs the Verilator runs (10 frames, incl. row-end drain); rows with back-pressure (measured ≥ 860 CLK2/MB) shown, the other 22 points are all within ±0.1 %:

| clip | QP | bits/MB (10 fr) | bits/MB (model input) | measured CLK2/MB | model CLK2/MB | error |
|---|---:|---:|---:|---:|---:|---:|
| film_crowd_run | 12 | 1269 | 1256 | 1008 | 1003 | -0.5 % |
| film_crowd_run | 16 | 972 | 959 | 914 | 910 | -0.4 % |
| film_crowd_run | 20 | 688 | 676 | 865 | 864 | -0.1 % |
| film_old_town | 12 | 1156 | 1157 | 928 | 930 | +0.2 % |
| game_minecraft | 12 | 678 | 721 | 910 | 917 | +0.8 % |
| game_minecraft | 16 | 540 | 574 | 872 | 875 | +0.3 % |
| syn_fractal | 12 | 244 | 237 | 872 | 872 | -0.0 % |
| syn_fractal | 16 | 203 | 197 | 864 | 864 | -0.0 % |
| syn_graphics | 12 | 164 | 161 | 863 | 864 | +0.1 % |
| syn_noisy | 12 | 1972 | 1971 | 1326 | 1314 | -0.9 % |
| syn_noisy | 16 | 1672 | 1671 | 1151 | 1146 | -0.4 % |
| syn_noisy | 20 | 1364 | 1363 | 1006 | 1009 | +0.2 % |
| syn_noisy | 24 | 1050 | 1049 | 862 | 866 | +0.4 % |
| vhs_old_town | 12 | 1717 | 1717 | 1187 | 1171 | -1.3 % |
| vhs_old_town | 16 | 1426 | 1425 | 1031 | 1034 | +0.3 % |
| vhs_old_town | 20 | 1111 | 1111 | 884 | 888 | +0.5 % |

All 40 points: mean |error| 0.2 %, max |error| 1.3 %.

The model reproduces the pure pipeline (843–844 CLK2/MB), A1's
back-pressure (+33 CLK2/MB at 1,044 bits/MB, +330 at 1,690) and the
1080p corpus numbers, so the bitstream-side mechanics (token counts and
lengths, FIFO thresholds) are right.

### 3.2 The I4x4 loop

Loop latency L = cycles from block N's last residual row entering the
transform to the first residual row of a block that depends on N. Target
pipeline (4-wide, every arrow a register):

| Step | Cycles | Cumulative |
|---|---:|---:|
| residual row 3 → forward horizontal (per row) | 1 | 1 |
| forward vertical (all 4 rows present) → coefficient rows out, 1/cycle | 1 (+3 serial) | 2 |
| quantise (DSP48: M, P) | 2 | 4 (+3) |
| dequantise (DSP48) | 2 | 6 (+3) |
| inverse horizontal (per row, as rows arrive) | 1 | 7 (+3) |
| inverse vertical, **all 16 outputs at once**, rounding | 1 | 11 |
| recon add + clip, into the neighbour edge registers | 1 | 12 |
| next block's prediction (V/H select, DC sum) | 1 | 13 |
| residual (subtract), register = issue | 1 | **14** |

So **L = 14**; the dependent block's period is 3 + L = 17 cycles. The
mode decision is not in the loop (it was made in S1). Producing the
whole inverse block at once (16-wide vertical pass, ~200 LUT) matters: the
right column a left-dependent block needs spans all four rows.

**Issue order.** With V/H/DC, block (x, y) depends only on (x−1, y) and
(x, y−1). Issuing in z-order serialises most of the MB; issuing by
**wavefront** (anti-diagonals x + y = 0…6, sizes 1-2-3-4-3-2-1) puts
up to 4 independent blocks in each loop shadow, and the 8 chroma blocks
(independent of luma) fill the remaining bubbles:

| L | serial (old style) | z-order, true deps | wavefront (V/H/DC) | wavefront, 9 modes |
|---|---:|---:|---:|---:|
| 10 | 205 | 142 | 111 | 142 |
| 14 | 265 | 174 | 124 | 175 |
| 18 | 322 | 203 | 145 | 208 |
| 22 | 382 | 235 | 169 | 244 |
| 30 | 502 | 299 | 217 | 316 |
| 44 | 709 | 408 | 298 | 439 |

(I4x4 MB period in cycles from the loop alone, steady state. *serial*:
every luma block waits for the previous one, as in the old core, whose
843 CLK2 at L = 44/53 also include its in-loop mode decision and a 66-CLK2
MB boundary; *9 modes*: adds the top-right dependency of the diagonal
modes.)

| MB type (L = 14, wavefront) | loop MB period |
|---|---:|
| I4 | 124 |
| I16 | 102 |
| P | 96 |
| S | 96 |

With the wavefront, L could grow to ~30 before I4x4 alone reaches 220
cycles: extra pipeline registers for timing closure cost little
throughput. The cross-MB dependency (an intra MB's x = 0 blocks wait for
the previous MB's x = 3 blocks) is included; MB *n*+1 issues as soon as the
port is free, so the inverse tail of MB *n* overlaps.

### 3.3 Budget per MB type

Every MB of the same type at a fixed bits/MB (MBs drawn from the corpus
within ±6 %), steady state at 100 MHz; S1/S2/S3 alone and the pipeline
together (the slowest stage, plus coupling through the buffers):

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

Sensitivity to L and to the coefficient-buffer depth (real I-frame MB sequences, middle 4 MB rows; steady cycles/MB / p99 MB period):

| stream | bits/MB | L 14, 2 slots | L 14, 4 slots | L 14, 8 slots | L 22, 4 slots | L 30, 4 slots |
|---|---:|---:|---:|---:|---:|---:|
| film_crowd_run_qp16 | 1137 | 242 / 320 | 242 / 320 | 242 / 320 | 242 / 320 | 248 / 320 |
| vhs_old_town_qp20 | 1136 | 255 / 286 | 255 / 286 | 255 / 286 | 255 / 286 | 255 / 286 |
| syn_noisy_qp24 | 1041 | 226 / 255 | 226 / 255 | 226 / 255 | 226 / 255 | 226 / 255 |
| game_minecraft_qp12 | 937 | 223 / 342 | 219 / 342 | 215 / 342 | 235 / 342 | 255 / 355 |

Reading the table:
- **I frames are bitstream-bound above ~400 bits/MB**; below that the
  loop (I4x4 124, I16x16 102, P 96 cycles) sets the pace.
- **P frames are analysis-bound up to ~700 bits/MB**: S1 takes 168 cycles with even MVs
  (6 candidates + 8 refinement points) and 232 with the full ±2
  refinement (24 points). ME candidate count × 4 cycles + 6 per phase:
  6 × 4 + 6 = 30, 8 × 4 + 6 = 38 (24 × 4 + 6 = 102); intra costs 70,
  decision 4, MC fetch 26.
- **P_Skip** MBs still pass S1 and S2 (S2 must produce their
  reconstruction for the reference); they cost S1's 168 cycles and ~0 in
  S3. An optional bypass (SAD = 0 at the skip MV ⇒ recon = prediction,
  skip S2) is not needed for the budget.
- **At 1,100 bits/MB the worst MB type is at ~250 cycles: margin ≈ 120
  cycles (≈ 33 %) to 370**, and still ≤ 370 at ~1,700 bits/MB.

### 3.4 Bitstream path: cycles vs bits/MB

Steady-state cycles/MB with every MB at the given density (I4x4), for the
bitstream options. "Word" = one CAVLC output (coeff_token + T1 signs,
one level, or total_zeros + run_befores). The new engine at K = 1 codes
one level per cycle; K = 2/4 code 2/4 levels per cycle (merged into one
≤ 32-bit word).

| bits/MB | new: 4-wide CAVLC + token packer | new, K=2 levels/cycle | new, K=4 levels/cycle | 2 x h264cavlc + token packer | 1 x h264cavlc + token packer | 2 x h264cavlc + h264tobytes | new CAVLC + h264tobytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| 100 | 124 | 124 | 124 | 191 | 215 | 191 | 124 |
| 300 | 124 | 124 | 124 | 325 | 376 | 325 | 124 |
| 500 | 148 | 136 | 135 | 360 | 419 | 360 | 161 |
| 700 | 170 | 147 | 146 | 375 | 429 | 375 | 228 |
| 900 | 202 | 149 | 146 | 379 | 428 | 381 | 292 |
| 1100 | 241 | 155 | 152 | 390 | 434 | 402 | 362 |
| 1300 | 286 | 161 | 154 | 397 | 438 | 452 | 424 |
| 1500 | 315 | 165 | 155 | 400 | 438 | 494 | 472 |
| 1700 | 356 | 174 | 156 | 406 | 440 | 549 | 529 |
| 2000 | 384 | 185 | 157 | 411 | 441 | 623 | 604 |

- The reused **h264cavlc** reads 1 coefficient per cycle (16 + 2 per
  block): one engine is over 370 from ~300 bits/MB; a luma/chroma pair
  is at 390 at 1,100 bits/MB even with CBP skipping. **h264tobytes**
  (≤ 4 bits per cycle) is over 370 at ~1,100 bits/MB whatever feeds it.
- At low QP a word carries only ~5 bits on average (most levels are ±1–3
  in 1–3 bits), so the bitstream side is word-bound, not bit-bound:
  1,100 bits/MB ≈ 215 words/MB at K = 1, ~90 at K = 2.
- **Recommendation (D2): a new Verilog CAVLC engine, K = 1, plus a new
  word-per-cycle packer.** 241 cycles at 1,100 bits/MB and 356 at 1,700.
  K = 2 (two chained suffixLength updates per cycle) is the upgrade if a
  later feature needs S3 headroom.

### 3.5 Corpus-like sequences

Real I-frame MB sequences (whole frame 0 of every corpus run, 8,160 MBs,
`--rows 0`), all MBs I4x4, including frame fill/drain and a 2,000-cycle
per-frame overhead:

| stream (I, frame 0) | bits/MB | cycles/MB (incl. frame overhead) | steady | worst MB row | p99 MB period | max MB bits |
|---|---:|---:|---:|---:|---:|---:|
| film_crowd_run_qp12 | 1256 | 258 | 271 | 317 | 377 | 2319 |
| film_crowd_run_qp16 | 959 | 214 | 226 | 272 | 344 | 2005 |
| film_crowd_run_qp20 | 676 | 175 | 183 | 225 | 300 | 1646 |
| film_crowd_run_qp24 | 458 | 148 | 151 | 186 | 256 | 1315 |
| film_old_town_qp12 | 1157 | 251 | 256 | 286 | 315 | 1909 |
| film_old_town_qp16 | 853 | 195 | 201 | 232 | 264 | 1598 |
| film_old_town_qp20 | 540 | 154 | 158 | 186 | 215 | 1313 |
| game_minecraft_qp12 | 721 | 188 | 203 | 252 | 342 | 2648 |
| game_minecraft_qp16 | 574 | 170 | 181 | 218 | 311 | 2271 |
| game_minecraft_qp20 | 435 | 150 | 156 | 179 | 279 | 1866 |
| syn_noisy_qp12 | 1971 | 386 | 388 | 390 | 406 | 2894 |
| syn_noisy_qp16 | 1671 | 358 | 360 | 365 | 393 | 2442 |
| syn_noisy_qp20 | 1363 | 308 | 310 | 316 | 365 | 2031 |
| syn_noisy_qp24 | 1049 | 228 | 229 | 238 | 316 | 1741 |
| syn_noisy_qp28 | 708 | 165 | 166 | 175 | 245 | 1419 |
| vhs_old_town_qp12 | 1717 | 364 | 366 | 369 | 384 | 1916 |
| vhs_old_town_qp16 | 1425 | 322 | 324 | 329 | 348 | 1592 |
| vhs_old_town_qp20 | 1111 | 250 | 252 | 258 | 282 | 1272 |
| vhs_old_town_qp24 | 773 | 174 | 175 | 180 | 194 | 967 |
| vhs_old_town_qp28 | 451 | 150 | 150 | 153 | 159 | 629 |

The other 20 points (< 400 bits/MB) are at 124–142 cycles/MB, worst MB row ≤ 163. *Worst MB row*: the slowest 120 consecutive MBs, which is what a row-locked input (§3.7) must sustain; *p99 MB period*: single-MB bursts, absorbed by the buffers.

Synthetic P frames (corpus residuals, retyped by the mix shown):

| profile | ME refinement points | bits/MB | S1 analysis | cycles/MB (steady) | p95 MB period |
|---|---:|---:|---:|---:|---:|
| desktop (95 % skip) | 8 | 14 | 168 | 168 | 168 |
| game (30 % skip) | 8 | 479 | 168 | 168 | 358 |
| film, high motion | 8 | 970 | 168 | 226 | 332 |
| worst: all P_16x16 | 8 | 1016 | 168 | 233 | 335 |
| worst: all intra in P | 8 | 1048 | 168 | 236 | 331 |
| desktop (95 % skip) | 24 | 15 | 232 | 232 | 232 |
| game (30 % skip) | 24 | 479 | 232 | 232 | 437 |
| film, high motion | 24 | 1000 | 232 | 232 | 354 |
| worst: all P_16x16 | 24 | 1004 | 232 | 234 | 331 |
| worst: all intra in P | 24 | 1020 | 232 | 232 | 341 |

- Every I frame up to 1,100 bits/MB averages ≤ 252 cycles/MB and its
  worst MB row is ≤ 272; the only frame above 370 is syn_noisy QP 12
  (1,971 bits/MB, ~480 Mb/s, outside the product range).
- Coefficient buffer depth: 4 slots are enough (sensitivity table in
  §3.3); 2 slots cost ≤ 2 % on the burstiest stream, 8 gain ≤ 2 %.

### 3.6 Pipeline overlap and frame-level overheads

- MB *n*'s bitstream (S3) runs while MB *n*+1 is in the loop (S2) and MB
  *n*+2 in analysis (S1). S3 starts an MB only when the whole MB is
  quantised (its header needs CBP), so S2 → S3 is MB-granular through the
  coefficient buffer.
- No drain at row ends: the MB order is fixed and the core counts MBs
  itself (§4.1), so row ends cost nothing beyond the left-neighbour
  availability change.
- Frame start: window prefetch of ref rows 0–1 (first 3 MB columns: 6 MBs
  × 384 B) plus pipeline fill; frame end: drain of ~3 MBs. Modelled as
  2,000 cycles/frame = 0.25 cycles/MB.
- Window refill per MB: 384 B read (and 384 B recon write) per ≤ 370
  cycles = 2.1 B/cycle at 100 MHz; with a 3-MB prefetch lead (> 1,000
  cycles) DDR latency (≈ 0.1–0.5 µs) is hidden.

### 3.7 The input side caps the budget (→ D8)

The 408 cycles/MB assume the input frame is spread over the whole 1/30 s.
With PLAN.md's 16-line double buffer (no frame buffer) the core must keep
pace with the *source's* line rate during active video:
- 1080p30 source: a 16-line MB row arrives every 16 × 29.6 µs = 474 µs
  → **395 cycles/MB**, per MB row (the vertical blanking cannot be
  banked). Fine against 370.
- **1080p60 (or 50) source, every second frame encoded: a row every
  237 µs → 197 cycles/MB** during the encoded frame, then idle for the
  skipped one. Above that the double buffer overflows. In the model, I
  frames above ~850 bits/MB and P
  frames with the full ±2 refinement (S1 232) exceed 197; P frames with
  even MVs (S1 168) fit only below ~700 bits/MB.

So 60 fps sources need the encoded frame buffered: see D8.

## 4. Interfaces

All handshakes are valid/ready: a transfer happens on a rising edge with
`valid && ready`; once `valid` is high it stays high and data stays
stable until the transfer; `ready` may depend on anything but `valid`
must not depend on `ready` (combinationally). `clk` is the only clock;
`rst` synchronous, active high.

### 4.1 Pixel input (MB order)

| Signal | Dir | Width | Meaning |
|---|---|---|---|
| `pix_valid`, `pix_ready` | in, out | 1 | handshake |
| `pix_data` | in | 32 | 4 samples, leftmost in bits 7:0 |
| `pix_sof` | in | 1 | first beat of a frame |
| `pix_eol` | in | 1 | last beat of the last MB of an MB row |

- Beat order per MB: 64 luma beats (16 rows × 4 beats, raster inside the
  MB), then 16 Cb beats (8 rows × 2), then 16 Cr beats. Luma and chroma of
  one MB are one atomic sequence on one port, so the HH-2 situation
  (chroma of the next row fed before that row's NEWLINE) cannot arise.
- The core counts MBs from `mb_width`/`mb_height` (per-frame control); it
  needs no NEWLINE. `pix_sof` and `pix_eol` are **checked**, not used:
  a mismatch with the core's own count raises `err_framing` (sticky,
  status register) and aborts the frame (watchdog path, §5). This is the
  NEWLINE rule turned into a check.
- `pix_ready` falls only when all 4 input slots are full.

### 4.2 Reference store (burst interface)

Two independent channels, each one transaction = one MB (384 B, tiled):

| Signal | Dir | Width | Meaning |
|---|---|---|---|
| `rd_req_valid`, `rd_req_ready` | out, in | 1 | read request handshake |
| `rd_req_addr` | out | 32 | byte address (384-B aligned within the buffer) |
| `rd_req_len` | out | 6 | 64-bit beats − 1 (47 for one MB) |
| `rd_valid`, `rd_ready` | in, out | 1 | read data handshake |
| `rd_data` | in | 64 | data, in address order; `rd_last` on the last beat |
| `wr_req_valid`, `wr_req_ready`, `wr_req_addr`, `wr_req_len` | out/in | | write request, same format |
| `wr_valid`, `wr_ready`, `wr_data`, `wr_last` | out/in | 64 | write data, in order |
| `ref_base`, `rec_base` | in (per frame) | 32 | buffer bases (ping-pong chosen by the PS) |

- Requests may be issued ahead of data (up to 4 outstanding reads); data
  returns in request order. No fixed latency is assumed: the window cache
  marks MB columns valid as data arrives, S1 waits on the valid bits.
- Phase 7 maps this to an AXI3 HP port (one MB = 6 bursts of 8 beats);
  simulation uses a memory model with random latency and random
  `rd_valid`/`wr_ready` gaps.
- Traffic per frame: recon write 3.13 MB, reference read 3.13 MB, NAL
  output ≤ 1 MB at 240 Mb/s: **7.3 MB/frame ≈ 218 MB/s** at 30 fps
  (PLAN.md §9 allows ~0.5 GB/s for mode A). I frames skip the reads; with
  an IDR interval of 1 the writes can be skipped too.

### 4.3 NAL / byte output

| Signal | Dir | Width | Meaning |
|---|---|---|---|
| `nal_valid`, `nal_ready` | out, in | 1 | handshake |
| `nal_data` | out | 32 | bytes in stream order, first byte in bits 7:0 |
| `nal_keep` | out | 4 | valid bytes (only the last word of a NAL may be partial) |
| `nal_last` | out | 1 | last word of the slice NAL |

The core emits the slice NAL (start code, NAL header, slice header, slice
data, rbsp trailing bits, emulation prevention applied). SPS/PPS come from
the PS (PLAN.md §3). The NAL FIFO absorbs DMA latency; `nal_ready` low for
long only stalls S3, then S2 (coefficient slots), then S1, then the input.

### 4.4 Per-frame control and status

Registers, written by the PS (Phase 7) or the bench, latched at `start`:

| Field | Width | Meaning |
|---|---|---|
| `mb_width`, `mb_height` | 7, 7 | 120 × 68 for 1080p |
| `qp` | 6 | slice QP (slice_qp_delta = qp − 26) |
| `slice_type` | 1 | I or P |
| `idr` | 1 | IDR picture (I only) |
| `frame_num` | 4 | mod 16, 0 for IDR |
| `idr_pic_id` | 16 | for IDR |
| `ref_base`, `rec_base` | 32, 32 | reference store buffers |
| `lambda_sel`, `me_ref_pts` | small | tuning (λ table offset, 8 or 24 refinement points) |
| `wd_limit` | 24 | watchdog: max cycles without MB progress |

Handshake: `start` (pulse, accepted when `busy = 0`), `busy`, `done`
(pulse when the last NAL word has been accepted). Status (readable after
`done`): `bits` (slice size), `mb_count`, `skip_count`, `intra_count`,
`cycles`, `max_mb_cycles`, sticky errors `err_framing`, `err_watchdog`,
`err_overflow` (any internal FIFO overrun, should be impossible).

The bench keeps the old CLI (`tb W H NFRAMES QP FEEDDELAY in.yuv out.264
rec.yuv`) and reads `TB_IDR_INTERVAL`; it drives these registers.

## 5. No deadlock by design

**Ownership instead of shared timing.** Every buffer slot has exactly one
owner at a time; ownership passes with a valid/ready token (the MB record)
from S1 to S2 to S3 and back as a "slot free" pulse. No stage assumes the
latency of another; READY/full flags are derived from slot counters that
the receiving side owns (the HH-8 lesson: no counter shared between the
input and output side of a buffer).

**Arbiters** (each grants a whole transaction, round-robin or fixed
priority as listed, never revoked mid-transaction):

| Arbiter | Requesters | Transaction | Policy |
|---|---|---|---|
| quantiser/dequantiser | AC path (S2 issue), luma DC path, chroma DC path | one block (4 rows) or one DC set (16 or 2 × 4 values) | DC paths first (they gate reconstruction); AC cannot starve DC because a DC request is only raised after its MB's AC blocks are in |
| inverse transform | AC blocks, I16 deferred inverse, chroma deferred inverse | one block (4 rows) | fixed: deferred (older MB) first |
| SAD unit | intra cost generators, ME candidates, refinement | one 16×16 (4 cycles) or one cost phase | sequenced by the S1 FSM (one requester at a time; no arbiter needed, a checker asserts it) |
| window cache read port | S1 SAD aligner, MC re-read | one 4-row read | S1 FSM sequenced |
| reference store | window refill reads, recon writes | one MB (384 B) | separate channels; requests round-robin if mapped to one port in Phase 7 |
| packer input | slice-header writer, MB header writer, CAVLC | the S3 sequencer selects in syntax order; one source at a time | ordered mux, not an arbiter |

**Where the T2 checkers attach** (`rtl/h264/sim/`, `ifdef SIM`):
- `vr_check` on every stage interface: pixel in, MB record S1→S2 and
  S2→S3, prediction buffer handshakes, CAVLC → packer, packer → NAL FIFO,
  NAL out, all reference-store channels.
- `port_owner_check` (CHECK_GRANT=1) on the quantiser, the inverse
  transform, the SAD unit and the window-cache read port; plain
  one-writer checks on the coefficient buffer, context store and window
  cache write ports.
- `liveness_check`: start/done per MB per stage with bounds S1 ≤ 400, S2
  ≤ 400, S3 ≤ 1,000 cycles *excluding* cycles where the downstream ready
  is low (busy/progress form), and per frame ≤ 4 M cycles (2× the
  real-time budget) with an always-ready NAL sink.

**Formal** (SymbiYosys + z3, `formal/`): the slot-ownership FSMs between
S1/S2/S3 (no slot owned twice, every slot eventually returned), the
quantiser and inverse-transform arbiters (mutual exclusion, grant held
to `done`, bounded wait under fair request behaviour), the scheduler's MB
counters (no MB skipped or repeated), and the packer's accumulator (no
overflow for words ≤ 32 bits). k-induction where possible, BMC depth ≥ one
MB of handshakes otherwise.

**Watchdog** (safety net only): if no MB completes S3 for `wd_limit`
cycles while `nal_ready` and the reference store are not stalling, the
core aborts the frame, resets the pipeline (not the control registers),
sets `err_watchdog`, reports the frame as dropped and requires the next
frame to be an IDR. Passthrough is unaffected (separate logic).

## 6. Resource estimate

Logic LUT6 equivalents, by analogy with the old core (4.4k LUT for a
1-sample loop + CAVLC + tobytes) and standard datapath costs; ±30 %.

| Block | LUT | FF | LUT-RAM | BRAM36 | DSP48 |
|---|---:|---:|---:|---:|---:|
| MB input buffer + current-MB array | 700 | 2,300 | | 2 | |
| S1 intra cost generators (I4x4, I16 incl. plane, chroma) | 1,500 | 800 | | | |
| S1 64-PE SAD unit + adder tree | 2,000 | 1,500 | | | |
| S1 window aligner (4 rows × 24 → 16 px, bank rotation) + ME control | 2,000 | 800 | | 24 | |
| S1 chroma window + chroma MC | 400 | 200 | | 12 | |
| S1 mode decision (λ table, costs) | 400 | 300 | | | 2 |
| MV predictor + P_Skip derivation | 300 | 200 | | | |
| S2 prediction (I4x4/I16/chroma/inter) + edge registers | 1,200 | 1,200 | | 0.5 | |
| S2 forward transform (4-wide) | 500 | 400 | | | |
| S2 quantise/dequantise + arbiter | 600 | 500 | | | 8 |
| S2 luma DC Hadamard + chroma DC | 500 | 500 | | | |
| S2 inverse transform (16-wide vertical) + recon | 800 | 600 | | | |
| S2 wavefront scheduler + deferred-AC buffer | 500 | 300 | 150 | | |
| Coefficient buffer + MB record FIFO | 200 | 200 | 100 | 1 | |
| Neighbour context store | 300 | 200 | | 1.5 | |
| S3 slice header + MB-layer writer | 1,200 | 500 | | | |
| S3 CAVLC engine (K = 1) | 1,800 | 900 | | | |
| S3 packer + EP + NAL FIFO | 900 | 500 | | 2 | |
| Reference store interface + FIFOs | 700 | 600 | | 2 | |
| Per-frame control, status, watchdog | 400 | 300 | | | |
| **Total** | **≈ 17k** (22k at +30 %) | **≈ 13k** | **≈ 250** | **≈ 45** (33 w/o chroma window) | **10** |

- **Against the ~26k LUT target: fits, ~17k nominal, 22k pessimistic.**
  Caveat: the old core's nextpnr report counted 8,453 LUT *sites* for
  4.4k logic LUTs + 0.8k LUT-RAM (Phase 6). If the 50 % rule is read in
  nextpnr sites, 17k logic LUTs may report as ~25–28k; step 8 measures it
  on the first synthesised blocks (D9).
- **Against PLAN.md §9** (mode A core + DMA + cache: 8–20k LUT, 10–30
  BRAM, 0–10 DSP): LUT at the top of the range, **BRAM over (33–45 vs
  30)**, DSP at the limit.
- **Mode A + mode B together.** Other blocks per §9: HDMI RX/TX, audio,
  colour + raster→MB, DDR/AXI ≈ 9–13k LUT; JPEG-LS 4× + tiler 12–25k.
  Total ≈ 38–43k LUT (72–81 % of 53k) with JPEG-LS at the low end, up to
  ~60k (does not fit) at the high end. BRAM: 45 + 23 (raster→MB) + 10–20
  + 8–16 + 4 ≈ 90–108 of 140 (fits; ~70 with D6/D8). So a single
  bitstream is plausible only with a small JPEG-LS (≤ ~15k) and is
  routing-risky above ~75 % LUTs; the two-bitstream fallback stays the
  default assumption until Phase 8 has numbers.

## 7. Verification plan

Per block, in this order (CLAUDE.md: cocotb bench before hardware):
1. **Python reference model** of the block's function (bit-exact),
   written from the standard, not from the RTL.
2. **Verilog RTL** under `rtl/h264/`, with the T2 checkers instantiated
   under `ifdef SIM` on its ports.
3. **cocotb bench** (`sim/h264/run.py <bench>`, Icarus): random stimulus
   with random valid/ready gaps on every port, compare against the model,
   checker counters must be 0; directed corner cases listed below.
4. **Formal** where listed in §5.

| Block | Reference model | Corner cases |
|---|---|---|
| forward/inverse 4×4, quant/dequant, DC Hadamards | 8.5.6–8.5.12, all QP 0–51, luma and chroma QP (Table 8-15) | extreme residuals ±255, QP 0 and 51, DC overflow, round-trip |
| intra prediction (I4x4, I16, chroma) | 8.3.1–8.3.4 incl. availability | frame edges, first row/column, plane clipping |
| S2 loop + wavefront scheduler | model of S2 = blocks above composed; recon == decoder | every MB type sequence, cross-MB dependencies |
| MV predictor + P_Skip | 8.4.1 | unavailable A/B/C, C→D substitution, intra neighbours, frame edges |
| ME + SAD + window cache | brute-force SAD over the same candidates | window edges, refill lagging (memory model stalls) |
| CAVLC engine | `sim/hardh264/cocotb/cavlc_model.py` (already independent; the h264cavlc bench reused) | nC tables 0–16+, chroma DC, level escapes, 16 nonzero, all-zero blocks |
| packer + EP | Python bit writer + `h264hdr.ebsp` | 00 00 0x patterns across word boundaries, 32-bit words, alignment/stop bit |
| MB/slice header writers | `mbstats.py` parser (round-trip) + ffmpeg trace_headers | every mb_type, CBP table, skip runs at row/slice end |
| reference store IF | memory model with random latency | 4 outstanding reads, back-pressure on all channels |

**Integration** (`sim/hardh264/regress.py --profile new`, Verilator):
ffmpeg decode with no warnings, decoder output == encoder reconstruction
for every frame (P frames included, deblocking off), long sequences (300
frames, IDR every 10), all QPs; `stress.py` with random back-pressure on
NAL out and the reference store, random input gaps, ≥ 10⁸ MBs over the
phase; cycles/MB vs bits/MB compared with this model (step 8).

## 8. Open decisions (each with a recommendation) [and each answered by the user]

1. **D1 — I4x4 issue order: wavefront vs z-order.** Recommend
   **wavefront** (dynamic list scheduling: per-block ready flags + an issue
   picker, ~300 LUT). I4x4 loop 124 vs 174 cycles at L = 14, and L can
   grow to ~30 for timing closure at little cost. Coefficients are stored
   by block index, so the bitstream order is unaffected. [Wavefront scheduling ounds good to me!]
2. **D2 — CAVLC and packer: reuse or rewrite.** Recommend **new Verilog
   CAVLC (4 coefficients in, 1 word/cycle out, K = 1) and a new
   word-per-cycle packer with EP**; keep `h264cavlc`/`h264tobytes` in the
   fork as references and for the old core. Reusing them fails the budget
   at one clock (h264cavlc pair 390, h264tobytes 362–402 at 1,100 bits/MB,
   §3.4); modifying the VHDL to 4-wide input is a rewrite anyway. [Yes, it's now appropriate to do a rewrite.]
3. **D3 — SAD or SATD for decisions.** Recommend **SAD + λ·bits in v1**
   (one shared 64-PE SAD unit; SATD costs ~1.5k LUT of Hadamard trees);
   SATD for I16 vs I4x4 as a Phase 9 quality item, measured against x264. [Dunno what any of that means. Maybe start with the smaller/easier one and add the bigger one as an optional "nice to have" in the project PLAN.]
4. **D4 — where the I4x4 mode decision sits.** Recommend **in S1, on
   source pixels** (top from the reconstructed row above, left from source).
   Keeps it out of the loop (A1: +9 CLK2 per pair in the old core); at the
   QPs this product runs (≤ 28) source ≈ reconstruction. Alternative: V/H/DC
   costs on reconstructed neighbours inside the loop (+2–3 cycles of L,
   ~+20 cycles/MB with the wavefront). [Whatever you think is best.]
5. **D5 — coefficient buffer depth.** Recommend **4 MB slots (1
   BRAM36)**; 2 slots cost ≤ 2 % on the burstiest stream, 8 gain ≤ 2 %. [Sure, I guess? I'm not sure why this triviality is worth asking about.]
6. **D6 — chroma reference: window cache or direct fetch.** Recommend the
   **chroma window cache (12 BRAM36)** for v1: deterministic, no DDR
   latency in S1. Alternative if BRAM is short (mode A + B in one
   bitstream): fetch the 2 × 9 × 9 chroma block per inter MB from DDR after
   the decision (prefetched one MB ahead), 0 BRAM, ~2.3 MB/frame extra reads
   in small bursts. [Sounds like a good plan.]
7. **D7 — reference layout in DDR.** Recommend **MB-tiled (384 B per
   MB)**: one burst per MB for both recon writes and window refills; the
   reference is never displayed, so raster order buys nothing. [Whichever layout makes the most sense; sounds like you've got it figured out.]
8. **D8 — input frame buffer for 50/60 fps sources (affects PLAN.md §3
   step 3).** With the 16-line double buffer the core must run at 197
   cycles/MB while a 60 fps source delivers the encoded frame (§3.7);
   I frames above ~850 bits/MB and P frames above ~700 bits/MB (or with
   24 refinement points) exceed that. Recommend
   **raster → MB through DDR**: write the encoded frame in MB-tiled
   order from the colour converter (3.1 MB), read it back at the core's
   pace (+187 MB/s for a 60 fps source); this also frees ~20 of the 23
   BRAM36 of the 16-line buffer. 30 fps sources would work without it
   (395 cycles/MB per row), but one path for both is simpler. Needs your
   decision since PLAN.md says "no input frame buffer". [That sounds like a great idea, honestly, freeing up all those BRAMs and still zero-copy. Plans change ;)]
9. **D9 — how the ~26k LUT limit is measured.** Recommend: nextpnr-xilinx
   **LUT sites** as reported by `rtl/h264/eval/pnr.sh` (what the tools
   say), checked on the first synthesised S2 + S3 blocks before S1 is
   written; if the site count runs ~1.6× logic LUTs as for the old core,
   the ME aligner (largest S1 block) is the first to trim (e.g. 2 rows ×
   16 px per cycle: 8 cycles per candidate, P-frame S1 ≈ 230 cycles,
   still within budget). [It's not a big deal; seems like area isn't really the concern here--area is.]
10. **D10 — clock if 100 MHz is at risk.** Recommend keeping **one 100 MHz
    clock**; the model shows the core at ≤ ~250 cycles/MB up to 1,100
    bits/MB, so **75 MHz** (306 cycles/MB at 1080p30) would still meet
    the worst MB type at 1,100 bits/MB and is the fallback before any
    second clock domain. The old core's Fmax limit (BRAM out → carry
    chain) is avoided by registering every BRAM output. [I insist on 1080p60, so I guess keep 100MHz?]
11. **D11 — level coding width (K).** Recommend **K = 1** level per
    cycle (simplest suffixLength logic); K = 2 only if S3 headroom is
    needed later (e.g. 1080p60, Phase 11). [No, let's go with K = 2 now if it's not too much harder.]
12. **D12 — P_Skip early bypass of S2.** Recommend **not in v1** (S2 has
    the time; one fewer path to verify); add when 1080p60 needs it. [Only if you find that you need it. Otherwise leave it til later (note it in the project PLAN).]
