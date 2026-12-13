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
