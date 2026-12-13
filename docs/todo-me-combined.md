# Combined branch: odd integer MVs (Q2) + coarse search (Q1)

2026-12-12. Branch `todo/me-combined` = `todo/odd-mv` (6570da0, with
the row-bank order in the default build) merged with `todo/coarse-me`
(f8aac79). Not merged into master. Per-task write-ups:
`docs/todo-q2-odd-mv.md`, `docs/todo-q1-coarse-me.md`.

`h264_core` parameters, all default 0 except `ME_RING`:

| Parameter | Effect |
|---|---|
| `ODD_MV` | any integer MV, bilinear chroma MC (`p_me` / `p_mc` `ODD`, `p_refwin` `ODDX`) |
| `ME_RING` | with `ODD_MV`: refinement pattern (1 = step-1 ring) |
| `ME_COARSE` | coarse search: gmv candidate and late probe (`p_coarse`, `p_me` `COARSE`) |

## What the merge changed beyond taking both sides

- `p_me`: one set of widths for both options. Ring slots = ring points
  (8, or 12 with `RING = 3`) + 1 for the probe; eval index 4 bit up to
  16 evaluations, else 5; `n_evals` is 5 bit.
- `p_coarse` parameter `ALL` (= `ODD_MV`): the probe visits every
  integer MV, (px − 32, py − 16) with px mod 65 and py mod 33 advancing
  by 23 and 5, as the model's `probe_all`. The vote takes odd MVs as
  they come. With `ALL = 0` the block is as on `todo/coarse-me`.
- `p_me` `BUG = 6` was taken by both branches: it stays "wrong
  row-rotation copy" (Q2); "gmv candidate de-duplicated" (Q1) is now
  `BUG = 7`.
- Benches: `pseq.coarse_of(dut, name, odd)` returns the model
  parameters for any combination; `pseq.probe_pan(..., every)` picks a
  probe MV that the top MB row can use too when the probe is odd.
  `test_p_coarse.py` takes `CO_ALL=1` with the harness at `ALL=1`.
- `build_core.sh` takes `VL_ARGS` (and still `VFLAGS`).
- `p/p_coarse.v` added to `rtl/h264/eval/pnr.sh`, `rtl/top/area.sh`,
  `formal/handoff/make_package.sh`.

## The four combinations

Regression: `regress.py --quick --profile new`, 54 cases, Verilator.
Cycles/MB is the mean over the 54 cases; the delta is per case against
0/0. LUT / FF: yosys per block (`sim/h264/tools/odd_mv/synth.sh`),
`p_refwin` + `p_s1` (which holds `p_mvpred`, `p_me`, `p_coarse`,
`p_pdec`, `p_mc`).

| `ODD_MV` / `ME_COARSE` | Regression | cycles/MB | delta mean (min … max) | `p_refwin` LUT / FF | `p_s1` LUT / FF | sum LUT | vs 0/0 | ltp `p_refwin` / `p_s1` |
|---|---|---:|---|---|---|---:|---:|---|
| 0 / 0 | 54/54 identical to master (`--ab`: streams, recon, per-frame cycles) | 136.11 | 0 | 2,287 / 3,424 | 2,032 / 2,848 | 4,319 | 0 | 12 / 13 |
| 0 / 1 | 54/54 conformant | 137.95 | +1.84 (−0.12 … +3.74) | 2,287 / 3,424 | 2,157 / 2,989 | 4,444 | +125 | 12 / 13 |
| 1 / 0 | 54/54 conformant | 135.16 | −0.95 (−4.68 … +2.51) | 2,866 / 3,444 | 2,095 / 2,923 | 4,961 | +642 | 12 / 13 |
| 1 / 1 | 54/54 conformant | 137.32 | +1.21 (−2.58 … +5.87) | 2,866 / 3,444 | 2,218 / 3,068 | 5,084 | +765 | 12 / 13 |

- Master's `p_refwin` + `p_s1` is 5,097 LUTs: the four builds are −778,
  −653, −136 and −13 against master.
- Conformant = ffmpeg silent and decode == recon for every case.
- The coarse search's cycles are Q1's open item (it is to be made
  cycle-neutral on this branch).

Standalone blocks (LUT / FF / ltp):

| Block | 0 / 0 | 0 / 1 | 1 / 0 | 1 / 1 |
|---|---|---|---|---|
| `p_me` | 1,086 / 1,831 / 12 | 1,197 / 1,917 / 12 | 868 / 1,835 / 12 | 993 / 1,921 / 12 |
| `p_mc` | 302 / 606 / 4 | same | 491 / 679 / 8 | same |
| `p_coarse` | | 62 / 59 / 8 | | 65 / 61 / 8 (`ALL = 1`) |

## Benches (Icarus), byte-exact against the model

| Bench | 0 / 0 | 0 / 1 | 1 / 0 | 1 / 1 |
|---|---|---|---|---|
| `p_refwin` | 2/2 | | 2/2 (`ODDX = 1`, on `todo/odd-mv`) | |
| `p_coarse` | | 1/1 | | 1/1 (`ALL = 1`: all 2,145 MVs probed) |
| `p_me` | 3/3 | 3/3 | 3/3 | 3/3 |
| `p_s1` | 3/3 | 3/3 | 3/3 | 3/3 |
| `core` | 9/9 | 9/9 | 9/9 | 9/9 |

Broken variants on the merged tree:
- caught: `p_me` `COARSE=1 BUG=7` (also with `ODD=1`), `p_me`
  `ODD=1 COARSE=1 BUG=6`, `p_s1` `ODD=1 COARSE=1 CO_BUG=2` and
  `MC_BUG=3`, `p_coarse` `ALL=1 BUG=2`, `p_coarse` `BUG=1`;
- not caught, as on `todo/coarse-me`: `p_s1` `COARSE=1 CO_BUG=1`
  changes no record in the `p_s1` sequences (the `p_coarse` bench
  catches it).

Data: `docs/phases/data/me-combined/`.

`bench_matrix.log` still shows `p_s1` at 1/1 with 2 of 3: its `t3_coarse`
picked a pan the top MB row cannot use. After the `probe_pan` change
`p_s1` is 3/3 and `core` 9/9 at 1/1 (re-run).

## Final state (2026-12-13): slot-sharing coarse search, default ODD c1c2 + coarse

The tables above describe the FIRST coarse scheme (two extra
evaluations). The branch now has the slot-sharing scheme ("z1s", see
`docs/todo-me-HANDOVER.md` for the design and the per-MB swapped slots)
and the default **`ODD_MV = 1`, `ME_RING = 2` (c1c2), `ME_COARSE = 1`**
(user's decision). Results at 3048a66 (RTL = the default commit's):

| Build | Benches | Regression (54) | cycles/MB mean, vs all-off (min … max) |
|---|---|---|---|
| all off (00) | `p_me` 3/3, `p_s1` 3/3, `core` 9/9 | identical to master (`--ab`) | 136.11 |
| even + coarse (01) | 3/3, 3/3, 9/9 | conformant | 136.01, −0.10 (−0.85 … +0.23) |
| c1c2 (c0) | 3/3, 3/3, 9/9 | conformant | 135.09, −1.02 (−4.50 … +2.36) |
| **c1c2 + coarse (c1, default)** | 3/3, 3/3, 9/9 | conformant | **134.99, −1.12 (−4.69 … +1.84)** |

1080p, QP 26, I + 2 P (cycles/MB of I / P1 / P2; decode == recon):

| Build | minecraft | crowd_run |
|---|---|---|
| master (= all off) | 133.43 / 125.45 / 126.24 | 127.84 / 125.40 / 125.90 |
| even + coarse | 133.43 / 125.38 / 126.15 | 127.84 / 125.24 / 125.79 |
| c1c2 | 133.43 / 125.82 / 127.29 | 127.84 / 128.77 / 129.05 |
| **c1c2 + coarse (default)** | 133.43 / 125.68 / 126.78 | 127.84 / 128.30 / 128.75 |

The default is up to ~3 cycles/MB slower than master on crowd_run P
frames (the odd-MV search; the coarse search itself is neutral or
faster). **User's decision (2026-12-13): acceptable.** The 1080p60
group-average clock target stays at 71.67 MHz; the extra cycles shrink
its ~10 % margin to roughly 8 %. Measured group averages (1 I + 9 P at
QP 26, × 489,600 MB/s): crowd_run 61.6 MHz on master → 62.9 MHz with the
default; minecraft 62.0 → 62.2 MHz.

Partial cycle attribution (crowd_run 1080p P frames, default build,
traced `p_s1`, `build/h264/trace/`): 13,451 inter / 2,869 intra MBs
(master 1,871 / 1,762 intra per P frame, the default 1,521 / 1,348: more
MBs go inter); ME go → done 78.8 cycles mean (10.2 evaluations); MC
go → done 25 cycles, 27 with a vertical chroma half-sample (5,774 of
13,451 inter MBs), i.e. "the same with one, 2 shorter without" holds in
the MC itself. Master's trace did not run (its `build_core.sh` ignores
`VFLAGS`), so the per-stage comparison is open. Follow-up ideas, not
implemented: start the 9th chroma line read with the last luma reads
(≤ 2 cycles on ~43 % of inter MBs; a few LUTs); register `{my, 4'd0} +
4 q` in `p_me` so `ly_y` is a 2-input add (ltp of `p_s1` with even +
coarse reads 15 against master's 13; ~11 FF, bit-exact).

Per-block yosys (LUT / FF / ltp): `p_s1` master 2,050 / 2,846 / 13,
default 2,268 / 3,019 / 13; `p_me` 1,093 / 1,831 / 12 → 1,013 / 1,882 / 12;
`p_refwin` 3,047 / 3,418 / 12 → 2,866 / 3,444 / 12; `p_coarse` 42 / 49 / 6.
`p_refwin` + `p_s1` + `p_coarse` is in `p_s1`: master 5,097, default 5,134
(+37). Data: `docs/phases/data/me-combined/coarse-z/`.
