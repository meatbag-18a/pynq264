# Mode A H.264 core: architecture specification (Phase 6b, A2)

**Status: approved 2026-12-11** (decisions D1–D12 in §8). Nothing here is
built yet. Settled inputs: PLAN.md §13 (decisions 2026-12-09 and
2026-12-11) and the design decisions of
[phases/06b-hardh264-extensions.md](phases/06b-hardh264-extensions.md).
Measured input: the old core's cycle profile,
[phases/06b-results.md](phases/06b-results.md) step 3 (A1). Budget check:
the cycle model `sim/h264/cycle_model.py` (A3, §3). The text marks each
choice settled in §8 with **(→ D*n*)**.

Contents: 1 overview · 2 stages and buffers · 3 cycle budget · 4 interfaces
· 5 no-deadlock design · 6 resources · 7 verification · 8 decisions.

## 1. Overview

One clock (`clk`, 100 MHz target), one slice per frame, 1080p30 =
8,160 MBs per frame → **408 cycles/MB**, target **≤ 370 worst case up to
1,100 bits/MB**. Built with headroom for 1080p60 (204 cycles/MB averaged
over a frame, §3.8) (→ D10). Samples move 4 per cycle (one 4-sample row
of a 4×4 block), coefficients 4 per cycle. Input frames come MB-tiled
from DDR (→ D8).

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
                                               │  2 levels/cycle)   │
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
  slice_qp_delta); a new Verilog CAVLC engine, K = 2 levels per cycle,
  and packer (→ D2, D11).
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
| S3 CAVLC engine | load 4 cycles per coded 16-coefficient block (overlapped), 2 cycles to first word, then **1 word (≤ 2 levels, K = 2) per cycle** | 2 block registers (load one, code the other) | coefficient buffer | packer |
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
| **Total** | | **≈ 45 BRAM36** (33 without the chroma window, D6); the input frame is in DDR (D8), no 16-line buffer | | |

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
within ±6 %), steady state at 100 MHz, CAVLC at K = 2 (→ D11); S1/S2/S3
alone and the pipeline together (the slowest stage, plus coupling through
the buffers):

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

Sensitivity to L and to the coefficient-buffer depth (real I-frame MB sequences, middle 4 MB rows; steady cycles/MB / p99 MB period):

| stream | bits/MB | L 14, 2 slots | L 14, 4 slots | L 14, 8 slots | L 22, 4 slots | L 30, 4 slots |
|---|---:|---:|---:|---:|---:|---:|
| film_crowd_run_qp16 | 1137 | 156 / 169 | 156 / 169 | 156 / 169 | 169 / 182 | 217 / 230 |
| vhs_old_town_qp20 | 1136 | 158 / 162 | 158 / 162 | 158 / 162 | 169 / 174 | 217 / 222 |
| syn_noisy_qp24 | 1041 | 156 / 161 | 156 / 161 | 156 / 161 | 169 / 174 | 217 / 222 |
| game_minecraft_qp12 | 937 | 147 / 209 | 144 / 209 | 140 / 209 | 169 / 254 | 217 / 302 |

Reading the table:
- **I frames are bitstream-bound above ~500 bits/MB**; below that the
  loop (I4x4 124, I16x16 102, P 96 cycles) sets the pace.
- **P frames are analysis-bound up to ~1,600 bits/MB**: S1 takes 168 cycles with even MVs
  (6 candidates + 8 refinement points) and 232 with the full ±2
  refinement (24 points). ME candidate count × 4 cycles + 6 per phase:
  6 × 4 + 6 = 30, 8 × 4 + 6 = 38 (24 × 4 + 6 = 102); intra costs 70,
  decision 4, MC fetch 26.
- **P_Skip** MBs still pass S1 and S2 (S2 must produce their
  reconstruction for the reference); they cost S1's 168 cycles and ~0 in
  S3. An optional bypass (SAD = 0 at the skip MV ⇒ recon = prediction,
  skip S2) is not needed for the budget (→ D12).
- **At 1,100 bits/MB the worst MB type is at 168 cycles (P, S1-bound):
  margin ≈ 200 cycles (≈ 55 %) to 370**; ≤ 179 at ~1,700 bits/MB. (K = 1
  gave ~250 at 1,100 bits/MB.)
- Loop latency matters more now that S3 is fast: L = 22 gives 169, L = 30
  gives 217 cycles/MB on dense I frames.

### 3.4 Bitstream path: cycles vs bits/MB

Steady-state cycles/MB with every MB at the given density (I4x4), for the
bitstream options. "Word" = one CAVLC output (coeff_token + T1 signs,
one level, or total_zeros + run_befores). The new engine at K = 1 codes
one level per cycle; K = 2/4 code 2/4 levels per cycle (merged into one
≤ 32-bit word). v1 is K = 2 (→ D11); "new CAVLC + h264tobytes" is at K = 2.

| bits/MB | new: 4-wide CAVLC K=1 + token packer | new, K=2 levels/cycle (v1) | new, K=4 levels/cycle | 2 x h264cavlc + token packer | 1 x h264cavlc + token packer | 2 x h264cavlc + h264tobytes | new CAVLC + h264tobytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| 100 | 124 | 124 | 124 | 191 | 215 | 191 | 124 |
| 300 | 124 | 124 | 124 | 325 | 376 | 325 | 124 |
| 500 | 148 | 136 | 135 | 360 | 419 | 360 | 141 |
| 700 | 170 | 147 | 146 | 375 | 429 | 375 | 194 |
| 900 | 202 | 149 | 146 | 379 | 428 | 381 | 252 |
| 1100 | 241 | 155 | 152 | 390 | 434 | 402 | 310 |
| 1300 | 286 | 161 | 154 | 397 | 438 | 452 | 373 |
| 1500 | 315 | 165 | 155 | 400 | 438 | 494 | 420 |
| 1700 | 356 | 174 | 156 | 406 | 440 | 549 | 479 |
| 2000 | 384 | 185 | 157 | 411 | 441 | 623 | 551 |

- The reused **h264cavlc** reads 1 coefficient per cycle (16 + 2 per
  block): one engine is over 370 from ~300 bits/MB; a luma/chroma pair
  is at 390 at 1,100 bits/MB even with CBP skipping. **h264tobytes**
  (≤ 4 bits per cycle) is over 370 from ~1,100–1,300 bits/MB whatever
  feeds it.
- At low QP a word carries only ~5 bits on average (most levels are ±1–3
  in 1–3 bits), so the bitstream side is word-bound, not bit-bound:
  1,100 bits/MB ≈ 215 words/MB at K = 1, ~90 at K = 2.
- **Decision (D2, D11): a new Verilog CAVLC engine at K = 2 (two chained
  suffixLength updates per cycle), plus a new word-per-cycle packer.**
  155 cycles at 1,100 bits/MB and 174 at 1,700 (K = 1: 241 and 356);
  K = 4 would add little (152 / 156).

### 3.5 Corpus-like sequences

Real I-frame MB sequences (whole frame 0 of every corpus run, 8,160 MBs,
`--rows 0`), all MBs I4x4, including frame fill/drain and a 2,000-cycle
per-frame overhead:

| stream (I, frame 0) | bits/MB | cycles/MB (incl. frame overhead) | steady | worst MB row | p99 MB period | max MB bits |
|---|---:|---:|---:|---:|---:|---:|
| film_crowd_run_qp12 | 1256 | 160 | 161 | 167 | 185 | 2319 |
| film_crowd_run_qp16 | 959 | 151 | 154 | 160 | 176 | 2005 |
| film_crowd_run_qp20 | 676 | 140 | 142 | 155 | 167 | 1646 |
| film_crowd_run_qp24 | 458 | 131 | 132 | 148 | 169 | 1315 |
| film_old_town_qp12 | 1157 | 157 | 158 | 162 | 168 | 1909 |
| film_old_town_qp16 | 853 | 152 | 152 | 156 | 160 | 1598 |
| film_old_town_qp20 | 540 | 139 | 141 | 149 | 155 | 1313 |
| game_minecraft_qp12 | 721 | 136 | 140 | 153 | 221 | 2648 |
| game_minecraft_qp16 | 574 | 132 | 135 | 144 | 220 | 2271 |
| game_minecraft_qp20 | 435 | 128 | 129 | 136 | 217 | 1866 |
| syn_noisy_qp12 | 1971 | 185 | 186 | 188 | 199 | 2894 |
| syn_noisy_qp16 | 1671 | 174 | 174 | 176 | 190 | 2442 |
| syn_noisy_qp20 | 1363 | 162 | 163 | 164 | 177 | 2031 |
| syn_noisy_qp24 | 1049 | 156 | 156 | 157 | 165 | 1741 |
| syn_noisy_qp28 | 708 | 153 | 154 | 154 | 160 | 1419 |
| vhs_old_town_qp12 | 1717 | 176 | 176 | 178 | 185 | 1916 |
| vhs_old_town_qp16 | 1425 | 165 | 165 | 166 | 172 | 1592 |
| vhs_old_town_qp20 | 1111 | 158 | 158 | 158 | 162 | 1272 |
| vhs_old_town_qp24 | 773 | 154 | 154 | 154 | 157 | 967 |
| vhs_old_town_qp28 | 451 | 147 | 148 | 150 | 154 | 629 |

The other 20 points (< 400 bits/MB) are at 124–128 cycles/MB, worst MB row ≤ 140. *Worst MB row*: the slowest 120 consecutive MBs, which is what a row-locked input (§3.7) would have had to sustain; *p99 MB period*: single-MB bursts, absorbed by the buffers.

Synthetic P frames (corpus residuals, retyped by the mix shown):

| profile | ME refinement points | bits/MB | S1 analysis | cycles/MB (steady) | p95 MB period |
|---|---:|---:|---:|---:|---:|
| desktop (95 % skip) | 8 | 14 | 168 | 168 | 168 |
| game (30 % skip) | 8 | 479 | 168 | 168 | 323 |
| film, high motion | 8 | 970 | 168 | 168 | 218 |
| worst: all P_16x16 | 8 | 1016 | 168 | 168 | 192 |
| worst: all intra in P | 8 | 1048 | 168 | 168 | 192 |
| desktop (95 % skip) | 24 | 15 | 232 | 232 | 232 |
| game (30 % skip) | 24 | 479 | 232 | 232 | 386 |
| film, high motion | 24 | 1000 | 232 | 232 | 304 |
| worst: all P_16x16 | 24 | 1004 | 232 | 232 | 257 |
| worst: all intra in P | 24 | 1020 | 232 | 232 | 257 |

- Every corpus I frame averages ≤ 186 cycles/MB, worst MB row ≤ 188,
  including syn_noisy QP 12 (1,971 bits/MB, ~480 Mb/s, outside the
  product range); up to 1,100 bits/MB ≤ 161. (K = 1: ≤ 252, and syn_noisy
  QP 12 at 386.)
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

### 3.7 The input side (→ D8)

The 408 cycles/MB assume the input frame is spread over the whole 1/30 s.
With PLAN.md's former 16-line double buffer (no frame buffer) the core
would have had to keep pace with the *source's* line rate during active
video: 395 cycles/MB per MB row for a 1080p30 source, but **197** while a
60 fps source delivers the encoded frame (a 16-line row every 237 µs),
which I frames above ~850 bits/MB (at K = 1) and P frames with 24
refinement points exceed.

Decision D8: the colour converter writes each encoded frame MB-tiled to
DDR and the core reads it back at its own pace. The core then only has
to average 408 cycles/MB over the frame at 30 fps, 204 at 60 fps, or over
a GOP if it has a spare input buffer (§3.8). Costs 3.1 MB of DDR per
input buffer and +~187 MB/s at 30 encoded frames/s.

### 3.8 1080p60 check (→ D10)

`cycle_model.py --section p60`: one core at 100 MHz, 1080p60 → **204
cycles/MB** (1,666,667 cycles per frame); 240 Mb/s CBR → 490 bits/MB on
average; IDR every 10 frames, the I frame at r = 3–5× the P-frame bits.
I frame: every MB I4x4 at the I-frame average; P frame: the film mix
(5 % skip, 75 % P_16x16, 20 % intra) or all P_16x16 at the P-frame
average. Frame cycles = steady cycles/MB × 8,160 + 2,000.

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

- **With 8 refinement points one core does 1080p60**: every frame at
  0.78–0.86 of the frame time (I frames 158–174 cycles/MB at 1,225–1,750
  bits/MB, P frames S1-bound at 168), so not even GOP averaging is needed;
  ~15 % margin.
- **With 24 refinement points it does not**: S1 takes 232 cycles/MB,
  every P frame is 1.14 frame times and the GOP 1.10; no input buffering
  helps. 24 points at 60 fps need S1 ≤ ~190 (e.g. overlap the MC fetch
  with the next MB's intra costs, or a second SAD unit).
- **K = 2 is what makes the I frame fit.** At K = 1 the I frame takes
  1.29–1.75 frame times (264–357 cycles/MB); the GOP still fits (0.87–0.92)
  but only with a second input frame buffer (lag up to 0.75 frame).
- Loop latency: L ≤ ~22 keeps I frames below 204 (L = 30: 217 on dense
  I frames, §3.3 sensitivity).
- DDR at 1080p60: input write + read 376 MB/s, recon + reference 376 MB/s,
  NAL 30 MB/s: **~0.78 GB/s** of the ~1.3 GB/s usable.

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
- Source (→ D8): a feeder (Phase 7) that reads the MB-tiled input frame
  from DDR (one 384-B read per MB) and stalls freely on `pix_ready`. The
  old core's NEWLINE rule (no chroma before the row's NEWLINE) belongs to
  its own feeder and does not apply here.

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
  output ≤ 1 MB at 240 Mb/s: **7.3 MB/frame ≈ 218 MB/s** at 30 fps; plus
  the input frame (D8) written and read, 6.3 MB: **13.6 MB/frame ≈
  0.41 GB/s** at 30 fps, ~0.78 GB/s at 60 fps (PLAN.md §9). I frames skip
  the reference reads; with an IDR interval of 1 the recon writes can be
  skipped too.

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
| S3 CAVLC engine (K = 2) | 2,100 | 1,000 | | | |
| S3 packer + EP + NAL FIFO | 900 | 500 | | 2 | |
| Reference store interface + FIFOs | 700 | 600 | | 2 | |
| Per-frame control, status, watchdog | 400 | 300 | | | |
| **Total** | **≈ 17.5k** (23k at +30 %) | **≈ 13k** | **≈ 250** | **≈ 45** (33 w/o chroma window) | **10** |

- **Against the ~26k LUT target: fits, ~17.5k nominal, 23k pessimistic.**
  Caveat: the old core's nextpnr report counted 8,453 LUT *sites* for
  4.4k logic LUTs + 0.8k LUT-RAM (Phase 6). The limit is measured in
  nextpnr-xilinx LUT sites (→ D9), where 17.5k logic LUTs may report as
  ~26–28k; checked on the first synthesised S2 + S3 blocks.
- **PLAN.md §9** was 8–20k LUT, 10–30 BRAM, 0–10 DSP for the mode A core
  + DMA + cache; updated 2026-12-11 to this estimate (17.5–23k LUT, 33–45
  BRAM, ~10 DSP).
- **Mode A + mode B together.** Other blocks per §9: HDMI RX/TX, audio,
  colour + raster→MB, DDR/AXI ≈ 9–13k LUT; JPEG-LS 4× + tiler 12–25k.
  Total ≈ 38–43k LUT (72–81 % of 53k) with JPEG-LS at the low end, up to
  ~60k (does not fit) at the high end. BRAM: 45 + 3 (input via DDR, D8)
  + 10–20 + 8–16 + 4 ≈ 70–88 of 140 (fits; ~58–76 with D6's fallback). So a single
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

## 8. Decisions (2026-12-11)

Reviewed by the user on 2026-12-11; D4 and D5 were left to the
orchestrator, which took the recommendation.

1. **D1 — I4x4 issue order: wavefront** (user). Dynamic list scheduling
   (per-block ready flags + an issue picker, ~300 LUT): 124 vs 174
   cycles/MB at L = 14, and L can grow for timing at little cost;
   coefficients stored by block index, bitstream order unaffected.
2. **D2 — CAVLC and packer: rewrite** (user). New Verilog CAVLC (4
   coefficients in) and a new word-per-cycle packer with EP;
   `h264cavlc`/`h264tobytes` stay in the fork as references and in the old
   core. Reusing them fails the budget at one clock (§3.4).
3. **D3 — SAD + λ·bits in v1** (user: start with the smaller one). SATD
   (Hadamard-based cost, ~1.5k LUT) is an optional nice-to-have in PLAN.md
   (§3, Phase 9), measured against x264.
4. **D4 — I4x4 mode decision in S1, on source pixels** (orchestrator;
   user: "whatever you think is best"). Keeps it out of the loop; at QP ≤
   28 source ≈ reconstruction, and S2 always predicts from reconstruction.
5. **D5 — coefficient buffer: 4 MB slots, 1 BRAM36** (orchestrator; an
   implementation detail). 2 slots cost ≤ 2 %, 8 gain ≤ 2 %.
6. **D6 — chroma window cache (12 BRAM36)** (user). Direct fetch from DDR
   after the decision (0 BRAM, ~2.3 MB/frame of small reads) is the
   fallback if BRAM runs short with mode A + B in one bitstream.
7. **D7 — reference MB-tiled in DDR (384 B per MB)** (user). One burst
   per MB for recon writes and window refills; the reference is never
   displayed.
8. **D8 — raster → MB through DDR** (user; changes PLAN.md §3, which said
   "no input frame buffer"). The colour converter writes the encoded frame
   MB-tiled to DDR (3.1 MB), the core reads it back at its own pace:
   no source-line-rate coupling (§3.7), the core can average over a GOP
   at 60 fps (§3.8), ~20 of the 23 BRAM36 of the 16-line buffer freed,
   +~187 MB/s of DDR at 30 encoded frames/s.
9. **D9 — timing before area** (user: "area isn't really the concern
   here — timing is"). Spend LUTs and FFs on pipeline registers, duplicated
   logic and registered BRAM outputs whenever that helps reach 100 MHz;
   don't save area at the cost of logic depth. The LUT count is still
   measured as nextpnr-xilinx LUT sites (`rtl/h264/eval/pnr.sh`), checked
   early on the first synthesised S2 + S3 blocks, as a sanity check against
   the ~26k target, not as the main constraint. Trimming the ME aligner (2
   rows × 16 px per cycle, P-frame S1 ≈ 230 cycles) is a last resort: it
   fits 1080p30 but loses the 1080p60 headroom (§3.8).
10. **D10 — one 100 MHz clock; Phase 6b's exit criterion stays 1080p30,
    but the core is built for 1080p60 headroom** (user: "I insist on
    1080p60"): K = 2 (D11), input via DDR (D8). 75 MHz (306 cycles/MB at
    1080p30) is kept only as a fallback note, not a plan. The 1080p60
    check is §3.8. **Update (user, 2026-12-11):** the clock is not fixed at
    100 MHz; the core must close timing at whatever clock suffices for
    1080p60: 489,600 MB/s × worst per-frame cycles/MB at 1080p60 / 240 Mb/s
    (≈ 185 → ≈ 91 MHz with the as-built cycles). **Refined (user,
    2026-12-11):** the Phase 6b target is the *group-average* clock (cycles
    averaged over an IDR group via the DDR input buffers) plus ~10 %
    margin, ≈ 72 MHz (floor ≈ 63–66 MHz); per-frame 91 MHz is the
    longer-term goal (PLAN.md "Later TODOs (timing)").
11. **D11 — K = 2 levels per cycle in the new CAVLC** (user: "if it's not
    too much harder"). Two chained suffixLength updates per cycle, ~300
    LUT more than K = 1; bitstream path 155 vs 241 cycles/MB at 1,100
    bits/MB (§3.4).
12. **D12 — no P_Skip bypass of S2 in v1** (user: only if needed). Noted
    in PLAN.md §3 as an optional later item; the 1080p60 check (§3.8)
    shows S1, not S2, is the P-frame limit, so it is not needed there
    either.

## Appendix: as built (2026-12-11)

Where the RTL of R1–R3 (and the R4 top level) differs from the sections
above. **The code is the truth**; this table keeps the spec honest until
the sections are rewritten after R4. "Pending" = in the working tree of
the R1b / R3b cleanup tasks, not committed yet; re-check when they land.
The R4 rows are built and conformance-tested (06b-results.md, R4).

| # | Spec says | As built | Where | Status |
|---|---|---|---|---|
| AB1 | S2 loop latency L = 14 (§2, §3) | **L = 18**: 15 in `s2_xform` + 3 in the `s2_ipred` predictor/issue path (recon on `ro_*` at edge e → picker e+1 → prediction register e+2 → accepted e+3). The model says L ≤ ~22 keeps I frames under 204 cycles/MB (§3.8) | `rtl/h264/s2/s2_xform.v`, `s2_ipred.v` | committed (R2/R3) |
| AB2 | levels: Baseline range | quantised levels **clamped to ±2063** (the largest CAVLC-codable level at suffixLength 0, level_prefix ≤ 15); the CAVLC sim flags anything outside | `s2_quant.v` (`LMAX`), `h264_cavlc.v` | committed |
| AB3 | DC paths share the quantiser through an arbiter (§5) | as specified, and each DC path is **two granted transactions** (quantise, then dequantise after the Hadamard), not one | `s2_xform.v`, `s2_qarb.v`, `s2_ldc.v`, `s2_cdc.v` | committed |
| AB4 | neighbour context store: written by S2, read by S1/S2/S3 (§2) | the pixel part needs **two read ports** (S1 top row, S2 MB setup), 512 × 64 bit, address `{mbx, word}`, byte-enable writes, `CX_LAT` = 2. R4: two BRAM copies with one write port each in `h264_core` | `s1_intra.v`, `s2_ipred.v`, `h264_core.v` | committed (R3); core: R4, conformance-tested |
| AB5 | S1 ≈ intra cost 12+12+16+8 cycles + decision (§2) | S1 intra at **~88 cycles/MB** (24-beat load, top-row read after the MB above is done in S2, 18-cycle parameter pass, 36 SAD passes, decision, out) — well under the S2/S3 limits for I frames | `rtl/h264/s1/s1_intra.v` | committed (R3); R3b area pass **pending** |
| AB6 | CAVLC: 2 cycles to the first word, then 1 word (≤ 2 levels) per cycle, 2 block registers (§2) | R1: **coeff_token + trailing-ones signs, each level pair, and total_zeros + run_befores as separate words**; **12 cycles** from the first row to the first word; **3 block registers** (load / analysis / coding) | `rtl/h264/h264_cavlc.v` | committed (R1) |
| AB6b | — | R1b: a block is max(1, ⌈levels/2⌉) tokens; the first token also carries coeff_token + T1 signs, the last one total_zeros + all run_befores (≤ 30 bits) | `h264_cavlc.v` | **pending (R1b)** |
| AB7 | MB-header writer emits packed header words | **one syntax element per word** (the Intra4x4 modes: 4 blocks per word) | `rtl/h264/h264_mbwriter.v` | committed (R1) |
| AB8 | S3 reads top nC from the shared context store (§2) | the MB writer keeps **its own row-above context** (bottom-row TotalCoeff and Intra4x4 modes, 128 × 56 bit) and the left MB in registers; no S3 port on the shared store | `h264_mbwriter.v` | committed (R1) |
| AB9 | coefficient buffer: 4 slots × 102 words (§2) | **128 words per slot** (address `{slot, blk[4:0], row[1:0]}`, S2's block numbering 0–26; 512 × 64 = one BRAM36, as budgeted); read latency 2 (registered BRAM output) | `h264_coef_feed.v`; R4: `h264_coefbuf.v` | committed (R1); feeder 8-entry FIFO **pending (R1b)** |
| AB10 | MB record: S1 decides, S3 derives the P_Skip / mvd details (§1) | the MB writer takes **mvd from S1** (`rec_mvdx/y` = mv − mvp) and an **"MV == P_Skip MV" flag** (`rec_skip`); S3 codes P_Skip iff that flag and CBP = 0. The intra core ties them to 0 | `h264_mbwriter.v` | committed (R1); S1 side: Track P |
| AB11 | S2 recon / pixels move 4 samples per cycle (§1) | S2's **recon is a whole 4×4 block per beat** (`ro_*`/`rec_*`, 128 bit, sample (x, y) at `[8(x+4y) +: 8]`, with MB position on `rec_*`) | `s2_xform.v`, `s2_inv.v`, `s2_ipred.v` | committed; `s2_inv` changes **pending (R3b)** |
| AB12 | one MB input buffer (4 slots, 2 BRAM36) read by S1 (128 bit) and S2 (32 bit) (§2) | S2 keeps its own **4-MB source buffer** (a BRAM18, AB17); S1 loads 24 × 128-bit rows (luma rows, then chroma rows `{Cr, Cb}`) into its own store (BRAM since A1, AB17). R4: each input beat goes to both in the same cycle, through a small row adapter for S1 (8 Cb rows held until the matching Cr row) and a 32-row FIFO (BRAM since A1), so S1's LOAD of the next MB is not paced by the input | `s2_ipred.v`, `s1_intra.v`, `h264_core.v` | committed (R3); core: R4, conformance-tested |
| AB13 | S2 → S3: S2 writes the coefficient buffer by block index, S2 adds CBP/TotalCoeff to the record (§2) | `s2_xform`'s `co_*` carries no MB number; `h264_coefbuf` assigns MBs by per-block-index sequence counters (block 24: queue of I16 MBs), stalls a beat until its MB owns the slot, counts 26/27 blocks per MB, derives CBP from `co_tc`, and holds an 8-entry record FIFO (pushed at the S1 → S2 transfer). No MB tag on `co_*` (R4 decision) | `rtl/h264/h264_coefbuf.v` | R4, conformance-tested |
| AB14 | per-frame control incl. `ref_base`, `rec_base`, `lambda_sel`, `me_ref_pts` (§4.4); NAL FIFO 8 KB (§2) | intra core: those fields absent; recon leaves on `rec_*`; one frame at a time (busy until the last NAL word and the last recon block; drain per frame); `mb_qp_delta` always 0 (one QP per frame); NAL buffering only in the packer (4 words); status adds `st_dropped`, `err_unsupported` (P requested); `st_max_mb_cycles` = largest interval between consecutive MB records into S3 | `h264_core.v` | R4, conformance-tested |
| AB15 | Intra4x4 modes in the record | S1/S2 carry **2 bits per block** (0 V, 1 H, 2 DC: the Intra4x4PredMode numbers); the MB writer takes 4 bits per block; zero-extended in `h264_coefbuf` | `s1_intra.v`, `h264_mbwriter.v` | committed / R4 |
| AB16 | one 64-PE SAD unit shared by intra and ME (§2, §6) | **two units**: `s1_sad64` in `s1_intra` and a second one for the ME (`p_me`), so ME and intra run concurrently (orchestrator decision 2026-12-11, docs/h264-pframes.md Phase 2 §2; +1,570 LUT, 790 FF) | `p_s1.v` / S1 | decided, Track P phase 2 |
| AB17 | buffers as in §2 (LUT-RAM where small) | **A1 (2026-12-11, area): BRAM with registered reads** for: `s2_ipred` per-MB parameters `kpar` (4 MB slots × 8 × 96 bit: top row + plane column terms, 1.5 BRAM36, read by the picker into P0, no added loop cycle; MB setup 19 steps instead of 18); `s2_ipred` source buffer (BRAM18, as before, now explicit); `s1_intra` source store (32 × 128 bit, 2 BRAM36, next window's row group prefetched one row per cycle); `p_mc` luma prediction buffer (32 × 128 bit, 2 BRAM36, luma reads every 4 cycles, rows 1–3 staged); core S1 row FIFO (32 × 128 bit, 2 BRAM36, first-word-fall-through, +1 cycle row latency). Still LUT-RAM: `p_me` `cur` (512-bit read per cycle), `s2_ipred` `R`/`B` (in the I4x4 loop) and its small per-context arrays, `p_mc` Cb/Cr, the core's `s1a_cbl/cbh`. +7.5 BRAM36 (48 → 55.5), −1,402 LUT-eq, cycles unchanged (06b-results.md, "Area reductions A1 / A2"). **Closure step 3 (timing): `kpar` back in LUT-RAM** (32 × 106 bit, 18 RAM32M; `kq` in flip-flops, same `p0_load` cycle), now with the sum of the word's 4 top samples (the I4x4 DC top sum, so P0 has no sum tree behind `kq`): the BRAM's clock-to-out started the worst P0 paths of P&R run 4. −1.5 BRAM36, +72 LUT-eq, L and cycles unchanged (06b-results.md, "Timing fixes for run 5") | `s2_ipred.v`, `s1_intra.v`, `p_mc.v`, `h264_core.v` | committed (A1; `kpar`: closure step 3) |
| AB18 | 64-PE SAD unit: \|a − b\| per sample, then an adder tree (§2) | **pair sums in stage 1** (Phase 7, carry positions): with df = a − b and s its borrow, stage 1 adds (df0 ^ s0) + (df1 ^ s1) + s0 per sample pair (`s1_sad_pair`: explicit LUT4/LUT2/CARRY4 under `SYNTHESIS`), stage 2 the two pairs of a row quad with s1 as carry-in, stage 3 the group sums plus the 4 left-over s3. Same outputs, same 4-cycle latency; −349 sites per instance | `rtl/h264/s1/s1_sad64.v` | committed (87f95c1) |
