# CAVLC K = 4 + 4-code run walker + header merge, trimmed (lead sub-agent, 2026-12-16)

Brief: `docs/prompts/agent-cavlc-k4-trim.md`. Branch **`cavlc-k4-trim`** (from `cavlc-k4-wip` d78d6e4; worktree
`build/wt_k4trim`, the main checkout was not switched; not pushed).

**Status (end of 2026-12-16, paused on main's instruction):** the user chose **option A** (K = 4 + 4-code walker +
T1 + T2 + header merge; T3 not merged, documented below). The two untried K = 4 spots were investigated (no win) and
a 13-bit level path was merged instead (b01fdb5). Final RTL = **b01fdb5**: h264_cavlc **3635 LUT / 2353 FF** (+976
LUT over master), h264_mbwriter 1428 / 848 (+213): **S3 +1189 LUT** block alone.

| gate on b01fdb5 | status |
|---|---|
| cavlc bench, 5000 blocks (5 tests) | pass (5/5, 0 mismatches, throughput unchanged) |
| cavlc bench, 100k blocks | **pass**: 5/5 (random 100,000 blocks, slmap 10,878, ltedge 3,000), 0 mismatches, checkers 0 |
| s3 (3 tests) | **passed on 53602a5** (same mbwriter; cavlc before b01fdb5); not re-run on b01fdb5 |
| s3 MBW_BUG=1 (streams) | fails as it must (on 53602a5) |
| 54-case `regress.py --quick --profile new --ab` vs master's model | **run**: NAL bytes + recon identical 54/54; cycles -3.3 % total, 12 cases with frames up by <= 0.43 cycles/MB (details below) |
| core bench | **not run** |
| s3 on b01fdb5 | **not run** |
| BUG variants on the merged RTL: cavlc BUG 1..8, s3 CAVLC_BUG 2..7, FEED_BUG 1, MBW_BUG 1 | **not run** (the trim agents ran theirs on their own branches: T1 BUG 1/6/8, T2 BUG 2/3/4/5/7) |
| 48 I-frame runs vs baseline | **not run** |

To continue: `build/wt_k4trim/build/chain2.sh` (its cavlc 100k line removed, as that passed) runs core,
s3 and every BUG variant via `build/heavy.sh`; then, last and once, the I-frame runs:
`build/heavy.sh python3 build/cavlc_k4/iframes.py build/wt_k4trim/build/vl_core_trim/tb_core
build/cavlc_k4/trim_iframes.jsonl crowd_run,old_town,minecraft,csgo,fractal,graphics,noisy,vhs_old_town 0,4,8,12,16,20`
against `build/cavlc_k4/ref_iframes.jsonl` (the model at that path is b01fdb5's; rebuild it with
`OUT=build/vl_core_trim sim/h264/verilator/build_core.sh` in the worktree if the RTL changes).

## Commits on `cavlc-k4-trim`

| commit | what |
|---|---|
| 9a5bc26, d78d6e4 | (from `cavlc-k4-wip`) K = 4 levels per token; merged header words (untested there) |
| e7459f9 | run walker 4 codes/clock |
| e681982 | merge `trim-1` (T1, tip 9ce6184) |
| 6f57acc | merge `trim-2` (T2, tip 7db85eb); only the BUG-list comments conflicted |
| 53602a5 | `h264_mbwriter` BUG=1 bench variant (merger fit limit 34 bits), `s3_tb` MBW_BUG |
| f365404 | this doc (first version, at the decision) |
| b01fdb5 | 13-bit levels from L on, impossible lane candidates dropped (-104 LUT, -140 FF) |

`trim-3` (T3, K = 3, tip 4bda8b1) is not merged: it competes with K = 4.

## Walker, 4 codes/clock (e7459f9)

Code i of a block's run piece is total_zeros (i = 0) or the run_before of the emitted nonzero of rank i. The
emitted nonzeros are the top ones, so their rank among the emitted equals A's rank `a_sa` (1..15); non-emitting
positions get rank 0 in the queue. Step k takes codes 4k..4k+3: lane m selects the position with rank {k, m}
(one LUT per position and lane, from registers) and a 16-way AND-OR of 7 bits; the last step is
popcount(emask)[3:2] (no code counter, no emask update, no hsb chains). A new stage joins the four codes in two
pairs; the accumulator adds both pairs per clock. Queue at A -> C as before.

- Bench (5000 blocks): 4/4 pass. Throughput: TC 12 small 5.26 -> 4.00, TC 14 small 5.46 -> 4.00 cycles/block
  (every "small" row now 4.00/4.01); latency in -> first word unchanged (14).
- Area: 3891 -> 4054 LUT (+163), 2474 -> 2600 FF. Walker endpoints shallower: q1 2505 -> 1875 ps, r_acc 2109 ->
  1944, wq_* <= 2507.

## Trim experiments (three sub-agents, block alone, `build/cavlc_k4/syn.sh`, from e7459f9 = 4054 LUT / 2600 FF / 160 CARRY4)

| idea | branch, tip | LUT | FF | CARRY4 | cycles | verdict |
|---|---|---|---|---|---|---|
| T1: W-stage levelCode class (3 bits replace 8 lt flags: `lt(sl) = m <= sl`), one 11-bit chain per lane (`~n - ~x`), gt from the chain, `lvl_code` on lc[11:0] | `trim-1` 9ce6184 | 3881 (-173) | 2568 (-32) | 87 (-73) | unchanged | merged |
| T2: a token with a pair over 32 bits goes through G/S twice (pass 1 {ct, lane 0, lane 1}, pass 2 {lane 2, lane 3} + run), each pass the normal 3-slot greedy rule; split bit decided at U -> V; S's sums/fits registered in G | `trim-2` 7db85eb | 3915 (-139) | 2525 (-75) | 160 | unchanged rows; words never more than before | merged |
| T3: K = 3 (div3/mod3 4-bit tables, 3 lanes, S {ct, pair01, lane 2}) | `trim-3` 4bda8b1 | 3664 (-390) | 2355 (-245) | 127 | TC 14 small 4.00 -> 4.89, TC 16 small 4.01 -> 5.62, big rows +0.5..1.5; model +21..23 cycles/MB on dense I frames | **not merged: decision for main** |

T1 checked its forms exhaustively (every 16-bit v, both adj values, sl 0..6) and added bench test `ltedge` and
BUG=8 (limit 30 taken as 32: fails 3 of 5 tests). T2 redefined BUG=7 (pass 2 loses lane 3: fails 4/4) and added a
SIM check of the split bit. T3 redefined BUG=6 for 3 lanes; all BUG 1..7 fail on it. Each ran its bench at 20,000
blocks (pass). T3's cycles/MB numbers are its own per-block model (S3 bound only), not measured: noisy QP 0 159.6
(K = 4) vs 182.7 (K = 3), noisy QP 8 116.7 vs 137.8, vhs_old_town QP 0 140.0 vs 163.0.

## Merged K = 4 + walker + T1 + T2 (6f57acc)

| block (alone) | LUT | FF | CARRY4 | LUT-RAM eq |
|---|---|---|---|---|
| h264_cavlc master | 2659 | 1633 | 82 | 56 |
| h264_cavlc 9a5bc26 (K = 4) | 3891 | 2474 | 161 | 56 |
| h264_cavlc e7459f9 (+ walker) | 4054 | 2600 | 160 | 56 |
| **h264_cavlc 6f57acc (+ T1 + T2)** | **3739 (+1080 vs master)** | **2493 (+860)** | 87 | 56 |

cavlc bench (5000 blocks): 5/5 pass (random, directed, throughput, slmap, ltedge), 0 mismatches, checkers 0;
throughput table identical to e7459f9's on every row; words out 14,957 -> 14,845 (T2's per-pass grouping).

wsta (block alone, ps), master -> 6f57acc: block worst 3543 (s_w0) -> **3326 (g_fall, new, T2)**; s_w0 3543 -> 2775;
s_l1/s_w1 3241 -> 2675; V's enables 2902 -> 2380; x_tok 2507 -> 3205 (the split bit from `u_lc`, T2; below the old
worst); u_lt 3055 (K = 4) -> 2318; slreg 2792 -> ~1800-1900; `a_sgn`/`a_t1` (unchanged logic) 3109/2923 ->
3224/3024 (abc noise: they moved 3062..3372 between runs of identical logic). No endpoint above master's worst.
Dumps: `build/cavlc_k4/syn/{base,a1,tw,m12}_h264_cavlc.wsta.json`, trim agents' `t1_*`, `t2_*`, `t3_*`.

## Header merge (b) (d78d6e4) and the s3 bench on 53602a5

| block (alone) | LUT | FF | CARRY4 | RAMB36 |
|---|---|---|---|---|
| h264_mbwriter master | 1215 | 771 | 113 | 1 |
| **h264_mbwriter d78d6e4** | **1428 (+213)** | **848 (+77)** | 117 | 1 |
| h264_packer, h264_pack_arb | not changed | | | |

`run.py s3` (K = 4 + walker + T1 + T2 + (b)): **3/3 pass** (streams byte-exact against models/bitstream.py, throughput,
highrate). `run_variant.py s3 MBW_BUG=1` (streams): fails as it must (NAL differs at byte 7). s3 highrate,
cycles/MB of the S3 stage alone (8x4-MB I pictures, no record gaps). The "R1b" column is the table in
`docs/phases/06b-results.md` (R1b), not re-run here:

| content | QP | bits/MB | R1b cycles/MB | this branch | MB header words | CAVLC words |
|---|---|---|---|---|---|---|
| noisy | 32 | 667 | 110.9 | 102.7 | 8.0 -> 1.9 | 60.1 -> 42.0 |
| noisy | 26 | 1085 | 122.6 | 104.3 | 8.0 -> 2.0 | 81.2 -> 51.8 |
| noisy | 18 | 1752 | 160.0 | **107.2** | 8.0 -> 1.8 | 144.2 -> 86.3 |
| noisy | 14 | 1996 | 177.7 | **110.3** | 8.0 -> 1.8 | 165.2 -> 98.8 |
| mixed | 20 | 1095 | 126.2 | 104.7 | 8.0 -> 2.0 | 85.3 -> 56.5 |
| mixed | 15 | 1380 | 127.8 | 108.1 | 8.0 -> 2.0 | 93.6 -> 66.8 |
| mixed | 11 | 1651 | 141.6 | 110.4 | 7.9 -> 2.0 | 114.7 -> 80.2 |
| mixed | 8 | 1961 | 155.7 | 119.9 | 8.0 -> 2.0 | 132.3 -> 96.7 |

S3 alone is now ~103-120 cycles/MB at up to 2,000 bits/MB, i.e. under the non-S3 floor (~135-147) the I-frame
baseline showed. Whole-core I-frame numbers: not measured (see below).

**S3 total, block alone: u_cavlc +1080 + u_mbw +213 = +1293 LUT** (target ~+500, acceptable +900).

Floorplan (estimate, not placed): cp31 placed master's 2659-LUT u_cavlc in 2586 of the rectangle's 4176 LUT positions
(62 %). Scaled the same way, 3739 LUT is about 3640 positions: **~87 %** of today's rectangle; at 70 % it needs
~5200 positions (about +25 %, e.g. ~15 more rows south at the same width). u_mbw's region (64-67 % on cp31) gets
+213 LUT: roughly +5 points.

## The two untried K = 4 spots, and a 13-bit level path (b01fdb5)

Time-boxed (user, 2026-12-16). Micro-synthesis of each piece alone (`synth_xilinx -flatten -abc9`, registered
outputs, scratch in `build/wt_k4trim/build/micro/`):

| piece | today | variant tried | result |
|---|---|---|---|
| V `lvl_code` (x4) | 43 LUT, 5 CARRY4 each | escape as ((lc >> sl) - 15) << sl, one constant | 75 LUT, and wrong at sl 0: rejected |
| G pair join (x2) | 58 LUT each | narrow shifts (a code has > 7 value bits only as the 28-bit escape, whose pair partner is <= 4 bits) | 67 LUT: rejected |
| S grouping (coeff_token + A + B) | 268 LUT | ct + A first, one shared 32-bit shift by B's length | 325 LUT, deeper: rejected |

So both named spots are already mapped close to minimal by abc. What did help, found while looking at where K = 4's
width goes (P's four 16-way level selectors and L/A/C's level registers):

- **13-bit levels from L on**: S2 clamps every CAVLC level to +-2063 (`s2_quant.v` LMAX; M_LD/M_CD are dequant
  pass-throughs, not levels), so L/A/C/T keep levels as 13-bit two's complement; the load flags (nonzero, +-1,
  sign) still use all 16 input bits, W sign-extends. The SIM range check (|level| > 2063 -> `sim_n_err`) moved from
  T to the input port (it could no longer see wide values at T; AC blocks skip the ignored DC).
- **Impossible lane candidates dropped**: the level at scan position j has index <= 15 - j, so lane k's selector
  skips positions j > 15 - k (6 of 64 terms).
- Result (block alone): **3739 -> 3635 LUT (-104), 2493 -> 2353 FF (-140)**, CARRY4 87. cavlc bench (5000) 5/5,
  throughput unchanged; wsta: no changed endpoint deeper (w_m 2691 -> 2659, w_gt 2411 -> 2337, a_lmask 2348 ->
  2078), block worst unchanged (g_fall 3326).
- Not verified: that the moved range check fires (no bench feeds an out-of-range level; the check is SIM-only).

## Header merge: how to take it out again

It is self-contained in `h264_mbwriter.v` (interface unchanged; nothing in h264_cavlc or the packer depends on it):
commits d78d6e4 (the merger + 8-word FIFO) and 53602a5 (its BUG=1 variant, `s3_tb` MBW_BUG, a test_s3 docstring line).
To remove it: `git checkout 48ac034 -- rtl/h264/h264_mbwriter.v` (master's mbwriter; no other master commit has touched
it since), then drop `#(.BUG(MBW_BUG))` from `sim/h264/tb/s3_tb.v` (or keep a `parameter BUG = 0` in mbwriter) and the
MBW_BUG line in `sim/h264/test_s3.py`. Saves 213 LUT / 77 FF (block alone); costs ~6 packer words/MB of MB headers.

## T3: K = 3 levels per token (not merged; for later, on request)

Branch **`trim-3`**, tip **4bda8b1** (9faf4fc + 4bda8b1 on top of e7459f9 = K = 4 + 4-code walker, before T1/T2).
`git diff e7459f9 trim-3`: `rtl/h264/h264_cavlc.v` +181/-164 lines, `sim/h264/test_cavlc.py` (slmap for 3 lanes).

**What it changes (h264_cavlc only, interfaces unchanged):**
- A -> C: level index li = rank - 1 - T1 as for K = 4 (`a_sa` - 1 - T1, a short subtracter); token = `div3(li)`,
  lane = `mod3(li)`, both 16-entry tables on the 4-bit li (plain `/3`, `%3` made yosys build divider chains: c_cl
  3433 ps, rejected; a 6-input table on {rank, T1} cost 3793 LUT, rejected). First-token lanes are li == s (s =
  0..2). Token count per block `ntok3` = ceil((TC - T1) / 3), a table on {TotalCoeff, T1}. `c_tok`/`c_k` 3 bits.
- T/W/Q/U/V: 3 lanes. Q composes 3 suffixLength maps (`q_sl[1..3]`, `slreg <= usl3`). V token 74 bits.
- G: joins lane 0 + lane 1 (pair, or pieces alone if over 32 bits); lane 2 registered alone (13 bits).
- S: 4 slots {0, 1: 32 bit; 2: lane 1 alone (split only); 3: lane 2 alone}, run piece alone = index 4. Joined pair:
  the K = 2 engine's 3-piece greedy rule on {ct, pair, lane 2} (slots 0/1/3); pair over 32: {ct, l0, l1, l2} alone.
- Run walker, output and run FIFOs: unchanged (4 codes/clock).
- BUG=6 becomes "lane 2 gets lane 1's suffixLength" (`smap[2] = smap[1]`). slmap test: prefixes of 0/3/6/9 levels,
  1..3 levels per token, 21 (start, lane-count) pairs, 1,806 blocks.

**Measured (block alone, `syn.sh`, by the T3 agent):**

| | LUT | FF | CARRY4 |
|---|---|---|---|
| K = 4 + walker (e7459f9) | 4054 | 2600 | 160 |
| **K = 3 + walker (4bda8b1)** | **3664 (-390)** | **2355 (-245)** | 127 |

wsta (ps, K = 4 -> K = 3): s_w0 3485 -> 3374 (block worst), x_tok/v_* 3029 -> 2902/2507, u_lt 3020 -> 2759, q_sl
2470 -> 1993; deeper but under 3485: s_lst 2802 -> 3137, c_tok 2129 -> 2487, pst 1831 -> 2071 (the ntok3 table),
s_l0 2687 -> 2775. Dumps `build/cavlc_k4/syn/t3_k3c.*`. Bench: 4/4 pass at 5,000 and 20,000 blocks; BUG 1..7 all
fail as they must (CAVLC_BLOCKS=2000).

**Cycle cost.** Bench throughput, cycles/block (K = 4 -> K = 3): TC 14 small 4.00 -> 4.89, TC 16 small 4.01 -> 5.62;
TC 8/10/12/14/16 big 8.16/9.21/10.09/10.88/11.19 -> 8.68/9.67/10.63/11.74/12.66; all other rows equal. Words out
(random test, 5,000 blocks) 14,957 -> 16,254 (+8.7 %). The T3 agent's per-block S3 model (max(load, tokens, words,
walker) + header words; script copied to `build/cavlc_k4/k3model.py`, untracked),
cycles/MB K = 4 -> K = 3: noisy QP 0 159.6 -> 182.7, noisy QP 8 116.7 -> 137.8, vhs_old_town QP 0 140.0 -> 163.0, i.e.
**about +21..23 cycles/MB on dense I frames**. Not measured on the core.

**Porting T1 and T2 to 3 lanes (not done):**
- T1 (W stage, `trim-1` 9ce6184) is per lane: the levelCode class (`w_m`, 3 bits for 8 flags), the 11-bit chain
  `~n - ~x`, gt from the chain (lanes > 0) and the 12-bit `lvl_code`. It ports as is with the lane loops at 3; lane
  0 keeps its own gt and adj. Expected about 3/4 of T1's -173: **~-130 LUT**.
- T2 (G/S two passes, `trim-2` 7db85eb): with K = 3, pass 1 = {ct, lane 0, lane 1}, pass 2 = {lane 2} + run when
  the pair is over 32 bits; S then has no split slot (slot 2 goes), s_idx stays 2 bits, `u_big` = gt32(l0, l1)
  only. K = 3's S is already smaller than K = 4's split S, so expect less than T2's -139: **~-50..-100 LUT**.
- Merge order that should conflict least: start from `cavlc-k4-trim` (T1 + T2 in), port 9faf4fc/4bda8b1's A -> C
  tables and the 3-lane loops; then G/S as above.

**Expected area of the options (block alone, LUT over master; estimates, not built):**

| option | u_cavlc | u_mbw | S3 total |
|---|---|---|---|
| C. K = 3 + walker + T1/T2 ported + header merge | ~+780..830 | +213 | ~+1000..1040 |
| D. as C without the header merge | ~+780..830 | 0 | ~+780..830 |

(These subtract from T3's measured +1005; the 13-bit level path and lane masking below would also port, see there.)

**What an implementer needs:** this section, `git show 9faf4fc 4bda8b1`, `trim-1`/`trim-2` for the W and G/S
forms, and the gates of the brief (cavlc incl. slmap with 3 lanes, s3, core, BUG 1..8 + MBW_BUG=1, the 54-case A/B
regression, the 48 I-frame runs). Keep the V skid's registered ready and the 4-code walker.

## Gates on the final RTL (b01fdb5)

### Core regression, 54 cases (`regress.py --quick --profile new --ab`)

Model `build/wt_k4trim/build/vl_core_trim/tb_core` (`sim/h264/verilator/build_core.sh`, this branch's RTL) against
`build/cavlc_k4/ref/tb_core` (master's core RTL: only `rtl/h264/eval/` changed between its 4ad7a68 and master).
Run `build/h264/regress/k4trim_quick_ab/` (main checkout's regress.py, unchanged on this branch). `--ab` also
requires equal cycles, so 26 cases are flagged "FAIL: FRAME lines differ" and kept with both runs' outputs:

- **NAL bytes and reconstructions identical in 54/54**: 28 cases pass outright (cycles equal too); in the 26
  flagged ones `cmp` of out.264/out_b.264 and rec.yuv/rec_b.yuv is equal for every case and every FRAME line agrees
  in bytes, qp, idr and p. The only difference is clk2. Both decode in ffmpeg == recon (regress's own check, passed
  for both runs).
- **Cycles**: the reference model was rerun on the 26 kept inputs for its FRAME lines (`build/wt_k4trim/build/refclk.sh`,
  streams reproduced). Total over all 54 cases 6,658,234 -> 6,437,699 cycles (**-3.3 %**). Largest gains:
  vhs_old_town 352x288 QP 2 163.5 -> 125.8 cycles/MB (-23 %), crowd_run QP 8 148.4 -> 128.2, minecraft 1080p QP 0
  150.8 -> 132.9, crowd_run QP 10 145.4 -> 128.6, minecraft QP 6 143.8 -> 131.0. Per case and per frame:
  `build/wt_k4trim/build/ab_cycles.txt`.
- **Cycles that went up** (the brief asks to report them): 21 frames in 12 cases, by +1 ... +45 cycles per frame
  (at most +0.43 cycles/MB, 017 old_town 208x120 QP 21, P frame at 120 bits/MB). All are low-rate frames (10 ... 708
  bits/MB, mostly P); per case the total goes up in 4 cases by <= 0.17 cycles/MB (+0.1 %: 015, 017, 035, 044).
  Likely cause (not verified): the added pipeline latency (the walker's pair stage, the header merger's E/M
  registers before its FIFO) shows where S3 is latency-, not throughput-bound. Not a throughput loss; the dense
  frames that set the clock all go down.

## Options that were put to main (decided: A)

All LUT numbers block alone; "S3 total" adds u_mbw/u_pk deltas (see below).

| option | u_cavlc | u_mbw | S3 total | cycles |
|---|---|---|---|---|
| A. K = 4 + walker + T1 + T2 + (b) (built, 53602a5; **chosen**, now +976 / +213 = +1189 with b01fdb5) | +1080 | +213 | **+1293** | best: s3 highrate table above |
| B. as A without (b) | +1080 | 0 | +1080 | + ~6 header words/MB back on the packer (est. +~5 cycles/MB at high rates) |
| C. K = 3 + walker + T1/T2 ported + (b) | est. +780..830 | +213 | **est. ~+1000..1040** | model: +21..23 cycles/MB on dense I frames vs K = 4 |
| D. K = 3 + walker + T1/T2 ported, no (b) | est. +780..830 | 0 | **est. ~+800** (within +900) | C's loss plus B's |

C/D are estimates: T3 measured +1005 for u_cavlc without T1/T2; T1 is per lane (3 of 4 lanes: est. -130), T2's
two-pass idea would replace K = 3's 4-slot split (est. -50..-100); not built. None of the options reaches ~+500.
Not attempted on K = 4 beyond T1/T2: the four V `lvl_code`s and G's pair shifters (the next places to look if
main wants option A trimmed further).

## Final block areas for the floorplan (block alone, b01fdb5)

| group | block | LUT | FF | LUT-RAM eq | CARRY4 | master LUT |
|---|---|---|---|---|---|---|
| u_cavlc region | h264_cavlc | 3635 | 2353 | 56 | 87 | 2659 |
| | h264_coef_feed (unchanged) | 23 | 33 | 55 | 5 | 23 |
| | h264_slicehdr (unchanged) | 83 | 34 | 0 | 15 | 83 |
| | **sum** | **3741** | 2420 | 111 | | 2765 (+976) |
| u_mbw region | h264_mbwriter | 1428 | 848 | 32 (+1 RAMB36) | 117 | 1215 |
| | h264_packer (unchanged; master's synthesis) | 1044 | 363 | 28 | 41 | 1044 |
| | h264_pack_arb (unchanged; master's synthesis) | 58 | 3 | 0 | 1 | 58 |
| | **sum** | **2530** | 1214 | | | 2317 (+213) |

Floorplan estimate (cp31's placed/synth ratio 2586/2659): u_cavlc ~3540 LUT positions = **~85 % of today's
rectangle** (4176); ~5060 positions for 70 % (~+21 %, e.g. ~13 rows more south at the same width).

## Remaining gates on b01fdb5 (main, 2026-12-16 ~21:55, after the merge c3e81c7)

Run from `build/wt_k4trim` (`build/chain3.sh`: s3 and the 16 BUG variants in parallel, user's request; core alone):

| gate | result |
|---|---|
| core bench | **pass, 9/9** (`build/g_core.log`; every frame "ffmpeg decode == RTL recon") |
| s3 bench on b01fdb5 | **pass, 3/3** |
| cavlc BUG 1..8 (2,000 blocks) | **all 8 caught** (each fails >= 1 test, as it must) |
| s3 CAVLC_BUG 2..7, FEED_BUG 1, MBW_BUG 1 (streams) | **all 8 caught** |

With the 100k cavlc bench (5/5) and the 54-case A/B regression (54/54 byte-identical) every correctness gate of the
brief has passed. Still to do (measurement, not a gate): the 48 I-frame runs against `build/cavlc_k4/ref_iframes.jsonl`.
