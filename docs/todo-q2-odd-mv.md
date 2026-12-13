# Task Q2: odd integer motion vectors with bilinear chroma MC

2026-12-12. Branch `todo/odd-mv` (not merged). PLAN.md "Later TODOs
(quality)", second bullet; Phase 6b step 7 leftover.

**Result.** Odd integer MVs gain 9.3 % BD-rate (PSNR-Y, IDR-10) on the
three step-9 clips, and 15.8 % on a larger crop. The RTL is on the
branch behind `h264_core` parameter `ODD_MV` (default 0 = today's
streams, bit-exact). With `ODD_MV = 1` the P path is 136 LUTs smaller
than master's (+111 FFs), `ltp` is unchanged in `p_refwin`, `p_me` and
`p_s1`, and the regression's mean cycles/MB fall by 0.95 (6 of 54
cases rise, by at most 2.5). The refinement stays at 8 points in one pass, so the ME uses none
of S1's spare cycles.

## What changed

| Piece | Today (v1) | `ODD_MV = 1` |
|---|---|---|
| MVs | even integer | any integer |
| ME candidates | rounded to even | not rounded |
| Refinement | step-2 ring, 8 points | step-1 ring, 8 points (`ME_RING = 1`, "r1") |
| Chroma MC | copy | bilinear, 8.4.2.2.2 with fractions 0 or 4 |
| Window luma read | even x, y | any x, y; rows come out in row-bank order |
| Window chroma read | 8 samples | 9 samples |

MV range, cost function, mode decision, mvpred and the bitstream are
unchanged. Half- and quarter-pel luma was not started.

## Step 1: model

`me.py` already had odd-MV support (`MeParams(even_only=False)`,
`chroma_pred` with the standard's formula). Added: `MeParams.pattern`
(named refinement patterns, `me.PATTERNS`) and `MeParams.cand_even`.
Defaults give today's model.

**Method** (`sim/h264/tools/odd_mv/oddmv.py`, as the 2026-12-11 tuning):
crowd_run, old_town, minecraft, frames 0–9 at 1080p, IDR every 10
(1 I + 9 P), QP 20/26/32/38, three 16 × 10 MB crops per clip
(480 MBs per picture). BD-rate is `eval_6b.bd_rate` on PSNR-Y, rate =
all bits of all crops and frames. Every stream was decoded by ffmpeg
and compared with the model reconstruction: 324 + 24 + 48 streams, all
equal.

Refinement patterns (points around the best candidate; raster order):

| Name | Passes | Points |
|---|---|---|
| base | 1 | step-2 ring (today, even MVs) |
| r1 | 1 | step-1 ring: the 8 neighbours |
| c1c2 | 1 | step-1 cross and step-2 cross |
| c1x2 | 1 | step-1 cross and the 4 step-2 diagonals |
| r1c2 | 1 | step-1 ring and step-2 cross (12) |
| r1r2 | 1 | step-1 ring and step-2 ring (16) |
| full2 | 1 | the full ±2 square (24) |
| r2c1 | 2 | step-2 ring, then step-1 cross around the new best |
| r2r1 | 2 | step-2 ring, then step-1 ring (the plan's 16-point mode) |

BD-rate against base (negative = fewer bits), P-picture mix over all
clips and QPs, and the ME's cycles:

| variant | points | crowd_run | minecraft | old_town | mean | skip % | intra % | odd-MV % | P bits/MB | evals/MB mean | max | ME cycles mean | max |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| base | 8 | 0 | 0 | 0 | 0 | 22.4 | 23.4 | 0.0 | 210 | 8.6 | 13 | 72.3 | 90 |
| **r1** | 8 | −16.4 | −4.5 | −7.0 | **−9.3** | 23.6 | 21.1 | 27.0 | 187 | 9.0 | 14 | 73.9 | 94 |
| c1c2 | 8 | −16.4 | −5.2 | −7.1 | −9.6 | 23.6 | 20.7 | 26.4 | 186 | 9.2 | 14 | 74.9 | 94 |
| c1x2 | 8 | −16.3 | −4.7 | −7.0 | −9.4 | 23.6 | 20.7 | 26.7 | 186 | 8.9 | 14 | 73.7 | 94 |
| r1c2 | 12 | −16.8 | −5.6 | −7.2 | −9.9 | 23.6 | 20.5 | 26.8 | 185 | 12.7 | 18 | 88.8 | 110 |
| r1r2 | 16 | −16.9 | −5.8 | −7.2 | −10.0 | 23.6 | 20.3 | 26.8 | 185 | 16.1 | 22 | 102.5 | 126 |
| full2 | 24 | −17.1 | −6.1 | −7.2 | −10.2 | 23.6 | 20.1 | 27.0 | 185 | 23.0 | 30 | 130.2 | 158 |
| r2c1 | 8 + 4 | −17.1 | −6.1 | −7.0 | −10.1 | 23.6 | 19.6 | 27.3 | 184 | 12.7 | 18 | 104.9 | 126 |
| r2r1 | 8 + 8 | −17.3 | −6.9 | −7.2 | −10.5 | 23.7 | 19.3 | 28.1 | 184 | 16.3 | 22 | 119.0 | 142 |

- **ME cycles** = 6 + 4 per evaluated MV + 16 per dependent phase (the
  candidates and each refinement pass). This matches the `p_me` bench
  (10 evaluations 78 cycles, 11 evaluations 82). The maximum is for the
  largest evaluation count seen.
- Allowing odd MVs is the gain. The pattern hardly matters: 8 points
  give −9.3 to −9.6 %, 24 points −10.2 %, two passes −10.5 %.
- The max evaluation count rises from 13 to 14 with r1 (+4 cycles):
  candidates are no longer rounded, so fewer of them coincide.
- `cand_even` (even candidates, odd only in the last pass) was not
  measured: those runs were dropped to save time.

Per clip and QP, base → r1 (P pictures):

| clip | QP | skip % | intra % | odd-MV % | P bits/MB |
|---|---:|---|---|---:|---|
| crowd_run | 20 | 0 → 0 | 18 → 12 | 58 | 720 → 625 |
| crowd_run | 26 | 0 → 0 | 16 → 11 | 57 | 385 → 318 |
| crowd_run | 32 | 4 → 5 | 14 → 12 | 52 | 185 → 143 |
| crowd_run | 38 | 15 → 18 | 13 → 12 | 41 | 77 → 58 |
| old_town | 20 | 0 → 0 | 44 → 39 | 21 | 493 → 474 |
| old_town | 26 | 2 → 2 | 22 → 18 | 26 | 133 → 122 |
| old_town | 32 | 42 → 44 | 5 → 2 | 21 | 35 → 24 |
| old_town | 38 | 66 → 69 | 4 → 2 | 14 | 13 → 9 |
| minecraft | 20 | 24 → 24 | 44 → 44 | 11 | 236 → 228 |
| minecraft | 26 | 28 → 29 | 40 → 42 | 9 | 135 → 131 |
| minecraft | 32 | 39 → 41 | 34 → 34 | 9 | 74 → 70 |
| minecraft | 38 | 49 → 49 | 26 → 27 | 6 | 39 → 37 |

**Larger crop.** A 16 × 10 crop has 29 % edge MBs, and MVs may not
leave the picture. One 40 × 22 MB crop per clip (880 MBs, picture
centre), base and r1 only:

| variant | crowd_run | minecraft | old_town | mean | skip % | intra % | odd-MV % | P bits/MB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| base | 0 | 0 | 0 | 0 | 11.7 | 21.4 | 0.0 | 268 |
| r1 | −20.6 | −6.2 | −20.4 | **−15.8** | 14.0 | 17.0 | 40.0 | 229 |

**Synthetic pans.** A 16 × 10 crop of frame 0 that moves by (dx, dy)
luma pel per picture. BD-rate of r1 against base:

| pan | crowd_run | minecraft | note |
|---|---:|---:|---|
| (1, 0) | −79.8 % | −75.9 % | base: every MB pays the 1-pel error; r1: 94 % odd MVs |
| (3, 1) | −75.8 % | −66.7 % | base 57–77 % intra at QP 20–26; r1 12–18 % |
| (−5, 3) | +0.3 % | −24.7 % | crowd_run stays 87–100 % intra with both: no candidate gets within ±2 pel of the motion (task Q1's subject) |

## Step 2: cost

### S1 cycles

| variant | extra evaluations (worst case) | extra ME cycles (worst case) |
|---|---:|---:|
| r1, c1c2, c1x2 (8 points, one pass) | +1 | +4 |
| r1c2 (12 points, one pass) | +5 | +20 |
| r1r2 (16 points, one pass) | +9 | +36 |
| r2c1 (second pass of 4) | +5 | +36 |
| r2r1 (second pass of 8, the "16-point ring") | +9 | +52 |
| full2 (24 points) | +17 | +68 |

A second pass costs 16 cycles of drain on top of its evaluations. The
cheap variant is r1: 8 points as today.

**The MC fetch is on S1's longest chain.** In a P picture S1's per-MB
time is intra costs (`s1_intra`) → decision → MC fetch. The ME runs
beside the intra costs and finishes earlier, which is where the spare
cycles are. The MC fetch has none: a first version whose fetch was 1 to
3 cycles longer raised the regression's cycles/MB by 0.65 on average.
The final version does not lengthen it (below).

### Area and depth (yosys `synth_xilinx -flatten`, `SYNTHESIS` defined, per block)

| Block | master | branch, default | branch, `ODD_MV = 1` | `ltp` master → odd |
|---|---|---|---|---|
| `p_refwin` | 3,047 LUT / 3,418 FF | 3,053 / 3,418 | 2,866 / 3,444 (`ODDX = 1`) | 12 → 12 |
| `p_refwin` with the general aligner (`EVEN = 0`) | | | 5,446 / 3,434 | 12 |
| `p_me` | 1,093 / 1,831 | 1,082 / 1,831 | 866 / 1,835 (r1); 957 / 1,876 (r1c2) | 12 → 12 |
| `p_mc` | 299 / 604 | 299 / 604 | 491 / 679 | 4 → 8 |
| `p_s1` (mvpred + ME + decision + MC) | 2,050 / 2,846 | 2,015 / 2,846 | 2,095 / 2,923 | 13 → 13 |

- BRAM, DSP and LUT-RAM counts are unchanged in every block.
- `h264_core` adds 8 FDRE with `ODD_MV = 1` (four copies of
  `s1_row[1:0]`).
- **Sum for `ODD_MV = 1`: `p_refwin` −181 LUT, `p_s1` +45 LUT:
  −136 LUTs, +111 FFs against master** (−107 LUTs against the branch's
  default build).
- The default build differs from master by a few LUTs per block (`p_refwin` +6,
  `p_me` −11, `p_mc` 0, `p_s1` −35). The logic is the same; abc's mapping moves with the
  source text.
- Standalone `p_me` is 227 LUTs smaller with `ODD = 1` and `p_mc` 192
  larger, but `p_s1` as a whole is +45: the per-block figures do not
  add up across the flattened hierarchy. The `p_s1` and `p_refwin`
  rows are the ones to use.

### The aligner: why not `EVEN = 0`

`EVEN = 0` costs +2,399 LUTs: stage 5's byte rotation goes from 4 to 8
ways over 768 bits, stage 6's row/word select from 6 to 12 ways over
512 bits. `ODDX = 1` avoids both:

- **Rows are not rotated.** Output row j is the picture line with
  line mod 4 = j, that is block row (j − y) mod 4. `ly_rot` (y mod 4)
  and `ly_rot_rep` ((j − y) mod 4 per row bank) go out with the data.
  - `p_me` reads its current-MB store in the same order. Each of the
    four memories now holds all 16 rows (the same 22 RAM32M: they were
    4 words deep in 32-word primitives) and is read at
    {q, (j − y) mod 4}.
  - `p_mc` writes result row j to buffer row (j − y) mod 4: two address
    bits.
- **Stage 6's freed select bit takes x mod 2.** Stage 5 still rotates
  by even amounts (4 ways); stage 6 picks one more byte of the circular
  24-byte row. It is the same 6-way select per output word as today.
- The A4 copies are kept: `l4_s` 12 × 2 bit, the stage-6 select 4 × 3
  bit (now {m, x mod 2}), `ly_tag_rep`. New: `ly_rot_rep` (8 FDRE),
  `ly_rot` (2).

The same row-order trick would save about 180 LUTs in the even-MV
build too (not done: the default must stay as it is).

### Chroma MC

- An odd luma MV component puts chroma at a half-sample position:
  xFracC or yFracC = 4. The filter is
  h = (xf ? a + b : 2a) + 1 per line and v = (h + (yf ? h_prev : h)) >> 2
  per sample: two rows of 8 adders, no multiplier. It sits in the write
  path of the chroma buffer.
- **Window supply.** A half-sample position needs 9 × 9 samples.
  - The 9th column is in the second word the chroma read already
    fetches (x mod 8 + 9 ≤ 16): `c_data` is 72 bits wide.
  - The 9th line is one more read per component (18 instead of 16),
    only when yFracC = 4.
  - Both stay inside the picture and the 3-MB-row window: the search
    area's bounds are even, so an odd component is at most 31 (15 in
    y), and the 9th sample is at most chroma column 8·mbx + 23 (line
    8·mby + 15). No extra DDR traffic.
- **Cycles.** The two extra reads are paid for elsewhere: `p_mc` issues
  its first reads in the `go` cycle and `p_s1` starts the MC from
  `S_DEC`. Decision → record is 2 cycles shorter than today without a
  vertical half-sample position and the same with one.

## Step 3: decision

| Gate | Measured | |
|---|---|---|
| ≥ ~5 % BD-rate at IDR-10, mean of the clips | −9.3 % (16 × 10 crops), −15.8 % (40 × 22 crop) | pass |
| < ~400 LUTs | −136 LUTs, +111 FFs | pass |
| whole-MB cycles/MB not higher | mean 136.11 → 135.16 over the 54 regression cases; 46 cases lower, 6 higher (≤ +2.5) | pass on the mean; see the regression note |

Variant: r1 (`ME_RING = 1`). c1c2 is 0.3 % better on these clips at the
same cycle cost, which is within the noise of the crop sample; r1 has
the simpler offsets. `ME_RING = 2` (c1c2) and `3` (r1c2) are in `p_me`
and pass its bench, but only r1 went through `p_s1`, the core and the
regression.

## Step 4: RTL on the branch

Parameters, all default 0 (today): `h264_core` `ODD_MV`, `ME_RING`;
`p_s1` / `p_me` / `p_mc` `ODD`, `p_me` `RING`; `p_refwin` `ODDX`.
New ports: `ly_rot`, `ly_rot_rep` (`p_refwin` → `p_s1`),
`cur_row_lo_rep` (`h264_core` → `p_me`); `c_data` is 72 bits with
`ODDX = 1`. The SAD unit's interface is unchanged.

### Benches (Icarus, `H264_BUILD_ROOT=build/h264/cocotb_q2`, final RTL)

| Bench | Default | `ODD = 1` (r1) |
|---|---|---|
| `p_refwin` | 2/2 | 2/2: 1,977 luma reads at any x, y in row-bank order with `ly_rot`, 1,100 chroma reads with the 9th sample |
| `p_me` | 3/3, max 82 cycles | 3/3, 686 MBs: every (MV, SAD, cost) in order, max 82 cycles; `RING = 2`, `3`: 3/3 each |
| `p_s1` | 2/2, median 112 cycles | 2/2, 588 P MBs: decisions and all 24 prediction rows exact; 29 inter MBs odd in x only, 22 in y only, 47 in both |
| `core` | 8/8 | 8/8: every NAL byte-exact against the model, recon exact, ffmpeg decode == recon; odd pans (1, 0), (−5, 3), (3, 1) and objects added |

Broken variants with `ODD = 1`, all caught:
- `p_me` `BUG` 1, 2, 3, 5 and the new 6 (a wrong copy of the row
  rotation in one current-MB memory);
- `p_s1` `MC_BUG` 1, 2 and the new 3 (no vertical filter) and 4 (luma
  rows not rotated), `ME_BUG = 6`, `WIN_BUG = 7` (a wrong copy in
  `ly_rot_rep`);
- `p_refwin` `BUG` 3, 5, 7.

### Regression (Verilator, `regress.py --quick --profile new`)

| Build | Result | cycles/MB, mean of the 54 cases |
|---|---|---:|
| branch default against master's RTL (`--ab`) | 54/54, streams, recon and per-frame cycle counts identical | 136.11 |
| `ODD_MV = 1`, `ME_RING = 1` | 54/54 conformant (ffmpeg silent, decode == recon) | 135.16 |

Cycles/MB with `ODD_MV = 1` against the default, per case:
- mean −0.95; range −4.68 to +2.51; 46 cases lower, 2 equal, 6 higher.
- The 15 cases whose streams have the same size (no odd MV chosen, or
  no P MB changed): −1.16 on average, never higher. This is the
  2-cycle-shorter decision → record path.
- The 6 higher cases (+0.5 to +2.5: minecraft 352×288 QP 11 and
  208×120 QP 16, noisy QP 1 and 3, fractal QP 0) code a different MB
  mix, so the comparison is not like for like there. The per-MB S1
  chain is not longer in any case (above).
- The first version (MC fetch 1–3 cycles longer) gave +0.65 on average
  and is not on the branch tip's RTL.

## Follow-up A: row-bank order in the default build (2026-12-12)

The row-order trick now applies to every build: `p_refwin` parameter
`ROWBANK` (default 1). The window returns its luma rows in row-bank
order with `ly_rot`; `p_me`'s current-MB memories hold all 16 rows and
`p_mc` writes its buffer rows by address, with even MVs too. Stage 6 of
the aligner is then a 3-way word select (it was 6-way). `ROWBANK = 0`
keeps the aligner's own row rotation (with `EVEN` 1 or 0).

Default build (`ODD_MV = 0`), yosys per block:

| Block | master LUT / FF / ltp | branch LUT / FF / ltp | delta LUT |
|---|---|---|---:|
| `p_refwin` | 3,047 / 3,418 / 12 | 2,287 / 3,424 / 12 | −760 |
| `p_me` | 1,093 / 1,831 / 12 | 1,083 / 1,831 / 12 | −10 |
| `p_s1` | 2,050 / 2,846 / 13 | 2,032 / 2,848 / 13 | −18 |
| **`p_refwin` + `p_s1`** | 5,097 / 6,264 | 4,319 / 6,272 | **−778** |

- This is more than the ~180 estimated: a 3-way select is one LUT per
  bit, a 6-way select two.
- `h264_core`: +8 FDRE (the four copies of `s1_row[1:0]`). BRAM, DSP
  and LUT-RAM counts are unchanged. The A4 copies are kept; the stage-6
  select copy is 4 × 2 bit (was 4 × 3).
- Gate: `regress.py --quick --profile new --ab` against master's RTL
  54/54, streams, recon and per-frame cycle counts identical.
- Benches: `p_refwin` 2/2, `p_me` 3/3, `p_s1` 2/2, `core` 8/8, with the
  same cycle figures as before. `ROWBANK = 0` passes with `EVEN` 1
  and 0.
- Broken variants caught in the default build: `p_refwin` `BUG` 3, 5, 7
  (a wrong copy in `ly_rot_rep`); `p_me` `BUG` 5, 6 (a wrong row-rotation
  copy in one memory); `p_s1` `MC_BUG` 2, 4 (luma rows not rotated),
  `ME_BUG = 6`, `WIN_BUG = 7`.

**What this does to the odd-MV cost.** `ODD_MV = 1` is unchanged
(`p_refwin` 2,866, `p_s1` 2,095), so it is still −136 LUTs against
master. Against the new default it is **+642 LUTs** (`p_refwin` +579,
`p_s1` +63), +95 FFs: the x mod 2 select is one more LUT per output bit
(512), and the rest is the 9th chroma sample and the filter. That is
above the ~400-LUT gate if the new default is the reference.

**Cheaper variant, model only: odd MVs in y only** (`MeParams.even_x`,
pattern `y1`: dx ∈ {−2, 0, 2}, dy ∈ {−1, 0, 1}, 8 points, one pass).
Odd y costs no aligner logic (rows are placed by address), and chroma
then needs only the vertical half of the filter and no 9th sample.

| variant | crowd_run | minecraft | old_town | mean | odd-MV % |
|---|---:|---:|---:|---:|---:|
| r1 (odd x and y) | −16.4 | −4.5 | −7.0 | −9.3 | 27.0 |
| y1 (odd y only) | −10.0 | −4.2 | −5.7 | −6.6 | 20.7 |

Same crops and QPs as step 1; 36 streams, ffmpeg-checked. Not built in
the RTL; its cost is an estimate of 100–200 LUTs over the new default
(the vertical adder row, the 9th-line reads and the `ly_rot` wiring
that is already there).

## Not measured

- **BD-rate on whole 1080p frames, and against x264.** One 10-frame
  1080p Verilator run took 617 s on the loaded VM; the 24 runs needed
  were stopped. The model is bit-exact with the RTL (benches above), so
  the crop figures stand for the RTL. If the 9–16 % carried over to
  whole frames, the IDR-10 gap to x264 (+101 %) would be about +70 to
  +82 %; that is arithmetic, not a measurement.
- The 54-case regression at 1080p is two 1-frame intra cases only, as
  in the quick profile: no 1080p P picture ran with `ODD_MV = 1` in
  Verilator.
- `ME_RING = 2` and `3` above the `p_me` bench; `cand_even`.
- No P&R (not allowed here): the `ltp` figures are the only timing
  evidence.

## Reproducing

`sim/h264/tools/odd_mv/README.md`. Data: `docs/phases/data/q2-odd-mv/`
(`model_sweep.jsonl`, `model_crop40x22.jsonl`, `model_pans.jsonl`,
`synth/`).
