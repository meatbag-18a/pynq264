# CAVLC K = 4 + 4-code run walker + header merge, trimmed (lead sub-agent, 2026-12-16)

Brief: `docs/prompts/agent-cavlc-k4-trim.md`. Branch **`cavlc-k4-trim`** (from `cavlc-k4-wip` d78d6e4; worktree
`build/wt_k4trim`, the main checkout was not switched; not pushed). **Status: stopped at the merge decision**
(brief step 3): K = 4 + walker + T1 + T2 is built and passes the cavlc bench, but lands at **+1080 LUT in
`u_cavlc` alone**, above the +900 "acceptable" line for the whole S3 change. The remaining big lever is K = 3, which
trades cycles for LUT, so the decision goes to main/the user (options below). The header merge (b) now passes the s3
bench (byte-exact) and has a broken variant; the remaining gates (cavlc 100k, core, all BUG variants, the 54-case
A/B regression) and the I-frame measurement wait for the decision, since they must run on the final RTL.

## Commits on `cavlc-k4-trim`

| commit | what |
|---|---|
| 9a5bc26, d78d6e4 | (from `cavlc-k4-wip`) K = 4 levels per token; merged header words (untested there) |
| e7459f9 | run walker 4 codes/clock |
| e681982 | merge `trim-1` (T1, tip 9ce6184) |
| 6f57acc | merge `trim-2` (T2, tip 7db85eb); only the BUG-list comments conflicted |
| 53602a5 | `h264_mbwriter` BUG=1 bench variant (merger fit limit 34 bits), `s3_tb` MBW_BUG |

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

## Options for main (the user decides)

All LUT numbers block alone; "S3 total" adds u_mbw/u_pk deltas (see below).

| option | u_cavlc | u_mbw | S3 total | cycles |
|---|---|---|---|---|
| A. K = 4 + walker + T1 + T2 + (b) (built, 53602a5) | +1080 | +213 | **+1293** | best: s3 highrate table above |
| B. as A without (b) | +1080 | 0 | +1080 | + ~6 header words/MB back on the packer (est. +~5 cycles/MB at high rates) |
| C. K = 3 + walker + T1/T2 ported + (b) | est. +780..830 | +213 | **est. ~+1000..1040** | model: +21..23 cycles/MB on dense I frames vs K = 4 |
| D. K = 3 + walker + T1/T2 ported, no (b) | est. +780..830 | 0 | **est. ~+800** (within +900) | C's loss plus B's |

C/D are estimates: T3 measured +1005 for u_cavlc without T1/T2; T1 is per lane (3 of 4 lanes: est. -130), T2's
two-pass idea would replace K = 3's 4-slot split (est. -50..-100); not built. None of the options reaches ~+500.
Not attempted on K = 4 beyond T1/T2: the four V `lvl_code`s and G's pair shifters (the next places to look if
main wants option A trimmed further).
