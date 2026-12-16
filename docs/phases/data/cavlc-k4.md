# CAVLC K = 4 + merged header words (sub-agent, 2026-12-16)

Brief: `docs/prompts/agent-cavlc-k4.md`. **Status: stopped after (a) on area.** (a) works in the CAVLC bench
but costs **+1232 LUT** in `u_cavlc` (block alone), against a budget of +700. As the brief asks, it is not on
master. The work is kept on the local branch **`cavlc-k4-wip`** (not pushed; made with plumbing, so the
shared worktree was not switched): 9a5bc26 has (a), d78d6e4 has (b) (written, **not tested**). Patches:
`build/cavlc_k4/k4_cavlc.patch`, `build/cavlc_k4/hdr_merge_mbwriter.patch`. Master's RTL is unchanged.

## Baseline (master rtl/h264 = 4ad7a68's, model `build/cavlc_k4/ref/tb_core`)

1080p frame 0, `TB_IDR_INTERVAL=1`, QP 0/4/8/12/16/20, all 8 regress.py sources (48 runs;
`build/cavlc_k4/ref_iframes.jsonl`). cycles/MB = FRAME cycles / 8160.

| source | QP 0 | 4 | 8 | 12 | 16 | 20 | bits/MB at QP 0 |
|---|---|---|---|---|---|---|---|
| noisy | **223.7** | 205.8 | 190.9 | 180.1 | 166.3 | 149.8 | 3188 |
| vhs_old_town | 209.1 | 194.4 | 183.6 | 171.4 | 153.5 | 137.0 | 2799 |
| crowd_run | 184.8 | 169.8 | 153.6 | 138.1 | 130.1 | 128.7 | 2231 |
| old_town | 183.7 | 170.0 | 155.2 | 141.5 | 133.0 | 132.9 | 2091 |
| minecraft | 153.5 | 147.0 | 142.1 | 138.1 | 134.8 | 134.7 | 1439 |
| csgo | 145.4 | 146.4 | 147.1 | 147.3 | 146.6 | 146.3 | 531 |
| fractal | 137.2 | 138.9 | 140.6 | 144.4 | 147.5 | 145.4 | 570 |
| graphics | 140.1 | 139.6 | 139.5 | 138.6 | 140.0 | 140.0 | 180 |

Worst 223.7 cycles/MB (noisy QP 0) → 1080p60 needs 223.7 × 489,600 = **109.5 MHz**; mean of the 48 runs 154.3
(75.6 MHz). Low-bit content sits at ~135–147 cycles/MB whatever the QP: that is the non-S3 floor, so S3
only needs to get below ~135 to be hidden.

**After: not measured.** The I-frame runs with the K = 4 model were deferred on main's instruction (heavy lock
needed for other work), and then not run because (a) stopped on area. A model with (a) only exists:
`build/cavlc_k4/vl_a/tb_core` (built, not run).

## (a) What was built (branch `cavlc-k4-wip`, 9a5bc26, `rtl/h264/h264_cavlc.v`)

- **Token selection by rank**: L→A adds the rank of every nonzero (gate-level popcount of the nonzeros at or
  above it, like the existing `b_nz`); A→C turns it into level index = rank − 1 − T1 → token (2 bits) + lane
  one-hot per position. P's next-token lane one-hots are one LUT from registers (`c_lane & c_tok == c_k`);
  the hsb chains (`a_la/a_lb`, `nla/nlb`) are gone.
- **W** 4 lanes (as today's 2). New stage **Q**: the four levels' suffixLength maps composed (table of the
  suffixLength after 1, 2, 3, 4 levels for start 1..6; absent lane = identity; f(0) = f(1)).
  **U**: start = first ? init : `slreg`, every lane's suffixLength is one 6:1 mux of 3 bits; the loop
  `slreg → slreg` is that mux (wsta 2792 → 1794 ps).
- **V** 4 × `lvl_code`, V/X skid kept (`v_rdy = !x_valid`). New stage **G** joins level pairs; **S** groups
  {coeff_token, pair 01, pair 23} with the K = 2 engine's 3-piece rule into slots 0..2, or, when a pair is over
  32 bits, sends every piece alone (slots 0..4, empty slots skipped); run piece appended as before.
- **Run walker** still 2 codes/clock, but with a one-block input queue loaded at A→C, so the next block can
  enter C while the walker finishes the previous one (a2c waits only for the queue, and only for blocks with a
  run piece).
- New `BUG=6` (lane 3 gets lane 2's suffixLength) and `BUG=7` (split token loses its last piece); new bench
  test `slmap` in `sim/h264/test_cavlc.py`: every start suffixLength 0..6 × every magnitude class of 1..4
  levels (10,878 blocks), end to end against the CAVLC model.

**Spill rate (K = 4 tokens over 32 bits)**, from mbstats of streams (per-block syntax-element lengths;
`build/cavlc_k4/blkmodel.py`, `groupmodel.py`): 4.3 % of tokens (noisy QP 12), 5.7 % (crowd_run QP 12, old core
streams). Words/MB with whole pieces vs. ideal bit-splitting: 96.3 vs 96.0 (noisy QP 12). At QP 0 (new-core
streams): words/MB greedy 143.8, the pair scheme built here 144.6 (noisy), 127.6 / 128.2 (vhs_old_town).
So **no 64-bit packer is needed**; not built.

Model estimates (not measured): walker 2 codes/clock averages 104.7–117.2 cycles/MB on noisy/vhs at QP 12–16
(above the 104 load floor; 4 codes/clock would be 58–65), 36.6 at noisy QP 0. With the queue it is averaged
over blocks, not per block; whether that keeps S3 under ~135 was not measured.

### Area (block alone, `synth_xilinx -flatten -abc9`, `build/cavlc_k4/syn.sh`, same flow for both)

| block | LUT | FF | CARRY4 | LUT-RAM (RAM32M) | DSP | BRAM |
|---|---|---|---|---|---|---|
| h264_cavlc master | 2659 | 1633 | 82 | 14 | 0 | 0 |
| h264_cavlc K = 4 | **3891 (+1232)** | 2474 (+841) | 161 | 14 | 0 | 0 |
| h264_mbwriter master | 1215 | 771 | 113 | 1 RAM64M | 0 | 1 RAMB36 |
| h264_packer master | 1044 | 363 | 41 | 7 | 0 | 0 |
| h264_pack_arb master | 58 | 3 | 1 | 0 | 0 | 0 |

(b) was not synthesised. Where the +1232 goes was not broken down (no per-part synthesis was run); by
construction it is two more W lanes (abs, levelCode, 13 comparisons each), two more `lvl_code`, the Q tables,
32-bit pair grouping in G/S, the rank popcounts and the wider V/X/selection muxes.

### Timing (wsta, cells' specify delays, block alone, master → K = 4)

Worst endpoint 3543 (s_w0 ← v_l0) → 3485 (s_w0 ← g_lp01). Per endpoint: `slreg` 2792 → 1794,
`w_lt*` 3336 → 3336, `a_sgn` 3109 → 3062, `s_l1`/`s_w1` 3241 → 2687/2814, `s_idx` 2786 → 2271; worse:
`s_ll` 2798 → 3221, V's enable path (`v_*` ← s_ll) 2902 → 3029, `x_tok` 2507 → 3029, `of_m` 2746 → 2881. New
endpoints: `u_lt` 3055, `g_*` 2929, `c_cl` 1934. No endpoint above master's worst. Dumps:
`build/cavlc_k4/syn/{base,a1}_h264_cavlc.wsta.json`.

## (b) merged header words (branch commit d78d6e4, `h264_mbwriter.v`): written, not tested

The elements go h_rem → E register → a merger (joins into ≤ 32-bit words, one element per clock, ahead of the
packer's grant) → an 8-word FIFO → the header port, so the packer path starts from a LUT-RAM read rather than
the 12:1 element mux. Not simulated, not synthesised.

## Gates

| gate | result |
|---|---|
| `run.py cavlc` with K = 4 (CAVLC_BLOCKS=5000; directed, throughput, slmap) | **4/4 pass**, 0 mismatches, checkers 0 |
| `run.py cavlc` full 100k, `s3`, `core`, BUG variants (old and new) | not run |
| `regress.py --quick --profile new` A/B, 54 cases | not run |
| I-frame cycles/MB after | not run (deferred, then stopped) |
| (b) anything | not run |

Bench throughput (cycles/block, K = 4, kind 0, nC 0): TC 8 small 4.00, TC 12 small 5.26, TC 14 small 5.46
(walker-bound: random positions give many run_before codes), TC 16 4.01; large levels are word-bound
(TC 16 big 11.2 words).

## Options for main

1. Accept +1232 LUT for (a) (its effect on the ~58–60 % u_cavlc region was not estimated; no placement run).
2. Trim (a): ideas not tried: compute the `lt` flags from the levelCode's leading one rather than 8 comparisons
   per lane; drop the pair-split fallback (5 slots) for a cruder one; K = 3.
3. Take only (b) (small; needs its tests) and leave the CAVLC at K = 2.
