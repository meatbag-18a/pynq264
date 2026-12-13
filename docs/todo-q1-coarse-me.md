# Q1: coarse motion search (study and RTL, 2026-12-12)

Task from PLAN.md "Later TODOs (quality)", first bullet. Branch
`todo/coarse-me`; not merged. Scripts: `sim/h264/tools/coarse_me/`
(README there). Raw results: `docs/phases/data/q1-coarse-me/`.

## Summary

- **Built: "vote + late probe"**, behind `ME_COARSE` / `COARSE`
  (default 0 = today's core). Two more evaluations per MB:
  - *gmv*: the dominant non-zero MV of the previous P picture (majority
    vote, two registers, no memory), as one more candidate;
  - *probe*: one rotating full-range MV per MB (two small counters; 561
    MBs in a row try every even MV once), evaluated after the refinement.
- **It fixes global motion.** Model, QP 26: a (10, 6) pan goes from
  99.9 % intra to 16 % (9 % from the second P picture on), a (−24, 12)
  pan from 100 % to 18 %, a (−4, 2) pan from 11.8 % to 9.0 %. On
  crowd_run's texture panned by (10, 6): 99.8 % to 22 %.
- **It does not help the step 9 clips.** BD-rate (PSNR-Y) −0.0 % mean
  (crowd_run −0.0, old_town −0.0, minecraft −0.1). These clips have no
  dominant MV.
- **An oracle bounds what any longer search can give**: the full-search
  best MV as one more candidate gains −0.4 % mean on the centre crop
  (minecraft −1.1 %), but **−8.8 %** on a bottom-left crop of minecraft
  (fast perspective motion). A 4:1 decimated pre-search gets −7.2 %
  there; the built scheme −0.9 %. Local fast motion needs a per-MB
  pre-search, which costs ≥ 1,000 LUT.
- **Cost of the built scheme**: +169 LUT, +145 FF, 0 BRAM, 0 DSP (yosys,
  `p_me` 1,093 → 1,201 LUT, `p_coarse` 61 LUT); `p_me`'s longest LUT
  path stays 12. With `COARSE = 0`, `p_me` is 1,091 LUT with the same
  flip-flops.
- **Cycles: the parameter-on core is slower.** The ME takes 8 more
  cycles in the worst case (go → done 82 → 90 in the bench; by the
  schedule 94 → 102 at 14 → 16 evaluations). Whole-MB cycles per MB of P pictures rise:
  131.6 → 134.6 in the quick regression, and by 2.2 to 6.9 at 1080p
  (125.4–126.2 → 127.6–132.8). **The gate "cycles/MB not higher" is not
  met with the parameter on.** The ME is already the longer branch of S1
  at the usual 9 or more evaluations, so its extra cycles are not hidden
  behind the intra costs. A cycle-neutral variant is sketched below; it
  is not built.
- Parameter off: 54/54 identical to master's RTL (streams, recon, cycle
  counts). Parameter on: 54/54 conformant.

## Method

**Model.** `sim/h264/models/me.py` got coarse-search options in
`MeParams` (all off by default; the self-test and the default streams are
unchanged). The per-sequence state (`CoarseState`) hangs on the
`ColMvStore` object, so the existing callers need no new argument.

| Option | Scheme | Extra ME cycles per MB |
|---|---|---:|
| `gmv="hist"` | (a) dominant non-zero MV of the previous P picture, from a histogram with a running maximum | 4 |
| `gmv="vote"` | (a) the same by a Boyer–Moore majority vote (two registers) | 4 |
| `ring=…` | (b) fixed offsets around mvp or zero (`cross8`: (±8, 0), (0, ±8); `ring8`: 8 points at ±8) | 4 each |
| `probe=K` | (b′) K rotating full-range probes per MB: counters (px mod 33, py mod 17) stepping by (10, 5) give the MV (2·px − 32, 2·py − 16); every even MV once per 561 probes | 4 K |
| `psad=N` | (c) row-subsampled pre-search: N rotating probes with a partial SAD (4 of the 16 rows: one window read and one SAD-unit cycle each); the best becomes one candidate | N + 4 |
| `dec4` | (c) 4:1 decimated pre-search: 4×4-mean pictures, every MV that is a multiple of 4 (153 positions of 16 samples); the best becomes one candidate | 39 + 4 on the existing SAD unit |
| `full` | oracle: full-SAD search of every even MV; the best becomes one candidate. Not buildable; the upper bound | (561 × 4) |
| `late` | probe / psad candidates are evaluated **after** the refinement ring instead of before it | 0 |
| `probe_all` | probes on all 65 × 33 integer MVs (for an odd-MV core) | 0 |

Every extra candidate is an even MV, clipped into the search area like
the other candidates, so no read leaves the window cache. Extra
candidates are not de-duplicated: a repeated MV costs a slot and changes
nothing, because only a strictly lower cost replaces the best.

**Synthetic pans** (`coarse.py pans`): `check_pframes` content, 480×272
(30×17 MBs), I + 9 P, QP 26. `cut_pan` is a (10, 6) pan with a scene cut
at P picture 5 into a (−12, 4) pan. A picture of 510 MBs is smaller than
the probe period (561), so the probe numbers are pessimistic for 1080p
(8,160 MBs: every MV is tried 14 times per picture). One run at 960×544
(2,040 MBs) checks that. `--clip-pan` pans frame 0 of a real clip
instead.

**Real clips** (`coarse.py clips`, `bd`): crowd_run, old_town, minecraft,
frames 0–9, IDR-10, QP 20/26/32/38, a 40×24-MB crop of the 1080p frame at
MB (16, 16) (640×384, 12 % of the frame; the model takes about 4 ms per
MB). BD-rate is PSNR-Y, `eval_6b.bd_rate`, bits of all 10 frames. A
second crop of minecraft (bottom left, MB (0, 40)) was added after the
first results.

**Conformance.** Every stream of these runs was decoded by ffmpeg
(`-xerror`) and compared with the model's reconstruction: 181 streams,
all equal. `me.py`'s self-test covers the options (decoder model ==
reconstruction). `check_pframes.py --quick --group me` on the changed
model: 15 cases, 0 failed.

## Results: synthetic pans

Intra MBs in P pictures (%) / P bits per MB. 480×272, QP 26, 9 P
pictures. "l" = late.

| Scheme | ME cycles | (−4, 2) | (10, 6) | (−24, 12) | (36, 0), beyond range | cut_pan |
|---|---:|---:|---:|---:|---:|---:|
| today | 0 | 11.8 / 106 | 99.9 / 854 | 100 / 860 | 100 / 859 | 99.9 / 889 |
| vote (gmv only) | 4 | 9.0 / 83 | 47.3 / 412 | 100 / 860 | 100 / 859 | 97.8 / 871 |
| probe1l | 4 | 9.4 / 83 | 44.2 / 382 | 36.0 / 312 | 100 / 859 | 72.5 / 642 |
| probe2l | 8 | 11.1 / 100 | 27.6 / 242 | 17.5 / 157 | 99.9 / 859 | 44.6 / 400 |
| **vote_probe1l (built)** | **8** | **9.0 / 83** | **16.3 / 148** | **17.6 / 155** | 100 / 859 | **34.7 / 317** |
| vote_probe2l | 12 | 9.0 / 83 | 14.7 / 133 | 13.6 / 122 | 98.8 / 858 | 29.0 / 266 |
| vote_probe4l | 20 | 8.8 / 82 | 13.6 / 123 | 15.4 / 138 | 98.7 / 858 | 25.6 / 233 |
| vote_psad8l | 16 | 9.0 / 83 | 10.0 / 95 | 14.0 / 125 | 98.1 / 858 | 20.2 / 189 |
| probe1 (early) | 4 | 11.2 / 100 | 14.1 / 127 | 23.0 / 204 | 100 / 859 | 27.7 / 249 |
| vote_probe1 (early) | 8 | 10.8 / 100 | 12.2 / 112 | 14.3 / 128 | 100 / 859 | 23.8 / 219 |
| psad8 (early) | 12 | 8.6 / 78 | 10.4 / 98 | 13.1 / 119 | 99.7 / 858 | 21.1 / 195 |
| cross8 | 16 | 17.6 / 155 | 36.5 / 322 | 100 / 860 | 100 / 859 | 72.8 / 661 |
| dec4 | 43 | 8.4 / 79 | 9.0 / 86 | 12.2 / 110 | 98.7 / 858 | 19.0 / 179 |
| full (oracle) | — | 8.3 / 78 | 8.9 / 86 | 12.0 / 110 | 97.5 / 858 | 19.0 / 179 |

Intra % per P picture (picture 5 of cut_pan is the cut):

| Scheme | (10, 6) | cut_pan |
|---|---|---|
| today | 100 in all 9 | 100 in all 9 |
| vote | 100, 100, 99, 81, 9, 9, 9, 9, 9 | 100, 100, 99, 81, 100, 100, 100, 100, 100 |
| probe1l | 75, 70, 70, 70, 70, 11, 11, 11, 11 | 75, 70, 70, 70, 100, 85, 71, 60, 54 |
| **vote_probe1l** | 75, 9, 9, 9, 9, 9, 9, 9, 9 | 75, 9, 9, 9, 100, 85, 9, 9, 9 |
| vote_psad8l | 18, 9, 9, … | 18, 9, 9, 9, 100, 11, 9, 9, 9 |
| dec4, full | 9 in all | 9, 9, 9, 9, 100, 9, 9, 9, 9 |

Other pan runs (QP 26):

| Case | today | vote_probe1l | Note |
|---|---|---|---|
| (10, 6), 960×544, I + 3 P: intra % per P picture | 100, 100, 100 | 34, 5, 5 | the probe covers a larger picture sooner |
| crowd_run frame 0 panned by (10, 6), 480×272, I + 5 P | 99.8 % intra, 343 bits/MB | 21.9 % (75, 9, 9, 9, 9), 89 bits/MB | real texture; oracle 8.4 %, 44 bits/MB |
| (−5, 3) odd pan, 480×272, even MVs | 100 % | 100 % | an even-MV search cannot follow an odd pan here |
| (−5, 3) with odd MVs and 16 points (`odd…` configs) | 13.1 % (45, 9, …) | 12.9 % late; 9.3 % (12, 9, …) with an early probe | the odd-MV search finds this pan by itself on the synthetic texture |
| crowd_run frame 0 panned by (−5, 3), odd MVs, I + 5 P | 10.6 % (12, 12, 12, 9, 9) | 9.4 % (12, 9, 9, 9, 9) | the same with probes on every integer MV (`probe_all`) |

- **Fixed offsets (`cross8`) make things worse**: 17.6 % intra on the
  (−4, 2) pan against 11.8 % today. A far candidate that wins the
  candidate stage by chance moves the ±2 refinement away from the
  neighbour-predicted MV, which was one step from the true one.
- The same happens with probes evaluated as candidates (`probe1`,
  `vote_probe1`: first P picture of the (−4, 2) pan 31 % intra against
  14 %). Evaluated **late** they can only win with a strictly lower cost
  than the refined best, and that loss is gone. The price: a late probe
  only hits the exact MV, an early one also hits within ±2 of it, so the
  early variants start faster on a long pan.
- **gmv alone cannot start**: nothing finds the pan, so there is no
  dominant MV (`vote` on (−24, 12): 100 %). It needs the probe.
- **The probe alone is slow** in a small picture: MBs above the first hit
  never get the MV, because A/B/C and the co-located MV only carry it
  right and down. gmv carries it to the whole next picture.
- The histogram and the vote gave the same streams in the runs made with
  both ((−4, 2) pan: `gmv` = `vote`, `gmv_probe1` = `vote_probe1`).
- A pan **beyond the range** stays intra with every scheme (the window
  cache bounds the range).
- **Scene cut**: the cut picture is intra; the new pan is found again
  two pictures later.
- `dec4` matches the oracle on pans.

## Results: real clips

BD-rate (PSNR-Y) against today's search, 10 frames, IDR-10, QP
20/26/32/38. Negative is better.

| Scheme | crowd_run | old_town | minecraft | mean | minecraft, bottom-left crop |
|---|---:|---:|---:|---:|---:|
| **vote_probe1l (built)** | −0.0 % | −0.0 % | −0.1 % | −0.0 % | −0.9 % |
| vote_psad8l | | | | | −1.8 % |
| dec4 | −0.0 % | −0.1 % | −0.7 % | −0.3 % | −7.2 % |
| full (oracle) | −0.0 % | −0.1 % | −1.1 % | −0.4 % | −8.8 % |

P-picture mix at QP 26 (skip % / intra % / P bits per MB):

| Scheme | crowd_run | old_town | minecraft | minecraft, bottom left |
|---|---|---|---|---|
| today | 0 / 4 / 275 | 2 / 27 / 120 | 15 / 51 / 165 | 18 / 72 / 97 |
| vote_probe1l | 0 / 4 / 275 | 2 / 27 / 120 | 15 / 51 / 165 | 19 / 69 / 95 |
| dec4 | 0 / 4 / 275 | 2 / 27 / 120 | 16 / 46 / 163 | 22 / 58 / 86 |
| full | 0 / 4 / 275 | 2 / 27 / 120 | 16 / 45 / 161 | 24 / 54 / 83 |

- On crowd_run and old_town even the oracle gains nothing: their intra
  MBs are MBs that no 16×16 even-integer MV predicts well, not MBs whose
  MV is out of reach. That part of the gap to x264 is sub-pel MVs and
  partitions.
- minecraft has fast perspective motion towards the picture edges. There
  the range matters (oracle −8.8 % on the bottom-left crop), but the
  motion differs from MB to MB, so a global MV and a sparse probe find
  little of it. Only a per-MB pre-search does.
- `mvfield.py` (source frames, no encoder) agrees: no clip has a dominant
  non-zero MV beyond ±2. The most frequent non-zero MV is (0, −2) at 9 %
  of the MBs (crowd_run), (−2, 0) at 28 % (old_town), (0, 2) at 24 %
  (minecraft).
- A QP 26 screen of more schemes on the centre crop
  (`screen_qp26.jsonl`, probes early): P bits/MB within 0.4 % of today's
  for `cross8`, `ring8`, `probe1`, `probe4`, `dec4`.

## Hardware cost

The built scheme is measured; the others are estimates argued from
`p_me` (candidate arrays → clip → picker → window read → SAD unit → cost
compare).

| Scheme | ME cycles/MB | LUT | FF | BRAM | State | Note |
|---|---:|---:|---:|---:|---|---|
| **vote + late probe** | 8 | **+169** | **+145** | 0 | MV 16 bit, count 13 bit, two counters 11 bit | built, measured |
| gmv by histogram instead of the vote | 8 | ~+40 more, est. | ~+20 | 1 (2K × 18) | 561 bins, running maximum | needs a 561-cycle clear per P picture; same streams as the vote in the runs |
| second late probe | +4 | ~+50 est. | ~+35 | 0 | | one more ring slot and clip |
| cross8 | 16 | ~150 est. | ~80 | 0 | none | harmful; not an option |
| psad N, late | N + 4 | ~200–300 est. | ~120 | 0 | best partial SAD and MV | a 1-read evaluation next to the 4-read one, a second compare |
| dec4 | 43 on the SAD unit | ≥ 1,000 est. | ≥ 500 | 1–2 | decimated window (3 MB rows) | 4×4 means of the refill beats and of the current MB; two 512-bit input muxes on the SAD unit or a second small SAD unit; over any cycle budget unless it gets its own unit |
| full | — | — | — | — | — | oracle only |

Measured (yosys `synth_xilinx -flatten`, per block;
`sim/h264/tools/coarse_me/synth.sh`):

| Block | LUT | FF | RAM32M | CARRY4 | Longest LUT path |
|---|---:|---:|---:|---:|---:|
| `p_me`, master | 1,093 | 1,831 | 95 | 106 | 12 |
| `p_me`, `COARSE = 0` | 1,091 | 1,831 | 95 | 106 | 12 |
| `p_me`, `COARSE = 1` | 1,201 | 1,917 | 95 | 108 | 12 |
| `p_coarse` | 61 | 59 | 0 | 13 | 8 |

Not synthesised: `p_s1` and the whole core with the parameter on (the
only new logic outside the two blocks is `p_coarse`'s instance wiring).

## Recommendation

1. **Keep "vote + late probe" as the coarse search** (built; default
   off). It is the only scheme here that removes the all-intra failure on
   pans for a small area cost (+169 LUT, no memory, no new datapath).
   It is also the half-budget variant: 8 ME cycles.
2. **Do not turn it on yet.** It costs 2 to 7 whole-MB cycles per MB at
   1080p, and the clock target is derived from that figure. Make it
   cycle-neutral first (next section), or accept the cost knowingly.
3. **Full-budget variant** if small pictures or fast recovery after a cut
   matter: `vote_psad8l` (16 ME cycles; first pan picture 18 % intra
   instead of 75 % at 480×272), about 200–300 LUT more. Not worth it at
   1080p, where one probe per MB already covers the picture 14 times.
4. **For BD-rate on game content the scheme to study next is a per-MB
   pre-search** (`dec4`: −7.2 % on the fast part of minecraft, −0.3 % on
   the centre crops). At ≥ 1,000 LUT it does not fit today's area. It
   becomes interesting if closure plan B2 frees LUTs, since its stores
   fit block RAM.
5. With Q2's odd MVs the probe should cover every integer MV
   (`probe_all`: counters mod 65 and 33) or be an early candidate; the
   model has both. Not built.

### Cycle-neutral variant (not built)

Between `mb_go` and the first candidate read there are 8 cycles in which
the window port and the SAD unit are idle: 4 for `p_mvpred`, 1 for
`me_go`, 3 for the candidate stage. Neither extra MV needs the
predictor. Their 8 reads can be issued in that gap:

- `p_s1` hands `p_me` the MB position, gmv and the probe at `mb_go`
  (if `win_ok`; otherwise as today);
- `p_me` clips and issues the two evaluations at once; their costs need
  mvp, so the bits stage runs for them after `go`;
- both results wait in two side registers (cost 22 bit, MV 16 bit) and
  enter the existing compare where the model has them: gmv after the
  co-located candidate, the probe after the ring. The skip SAD stays the
  first regular evaluation.

Estimate: +60 to 80 LUT, +80 FF on top of the built scheme, and the same
model (`me.py` unchanged). It touches the same `p_me` schedule as Q2's
`ME_RING`, so it is best done after the two branches are combined.

## RTL (branch `todo/coarse-me`)

| File | Change |
|---|---|
| `rtl/h264/p/p_coarse.v` (new) | the vote and the probe counters; bit-exact with `me.CoarseState` |
| `rtl/h264/p/p_me.v` | parameter `COARSE` (default 0); inputs `gmv_valid`, `gmv_x/y`, `prb_x/y` (integer pel, even, sampled at `go`); candidate 7 = gmv (clipped, not de-duplicated); ring slot 8 = the probe (clipped, after the 8 ring points); eval counters 5 bit (the eval index and the tags stay 4 bit: at most 6 + 1 + 8 + 1 = 16 evaluations); `n_evals` is 5 bit; `BUG = 6` |
| `rtl/h264/p/p_s1.v` | parameters `COARSE`, `CO_BUG`; `p_coarse` in a generate (`mv_valid` = the result of an inter MB in a P picture, `adv` = `me_go`) |
| `rtl/h264/h264_core.v` | parameter `ME_COARSE` (default 0) → `p_s1` |
| `sim/h264/tb/me_tb.v`, `p_s1_tb.v` | the new ports and parameters |
| `sim/h264/verilator/build_core.sh` | `p_coarse.v` in the list; `VL_ARGS` for top-level parameters |

- `COARSE = 0`: `p_coarse` is not instantiated, and every new array
  bound, counter width and loop collapses to today's (`NC = 7`,
  `NR = 8`, `EW = 4`, `PW = 3`).
- The A4 structures are untouched: the four current-MB banks with
  `cur_row_rep` / `ly_tag_rep`, the SAD unit's interface, `p_refwin`.
- No new compare or select chain: the gmv candidate uses the existing
  clip and picker (8 entries instead of 7), the probe is a ninth ring
  slot, its clip is registered in the existing `P_C2` cycle.
- State the model must share: the probe counters and gmv live from reset
  on, over I pictures and from sequence to sequence. The core's pipeline
  abort (`prst`) resets them.
- File lists **not** touched (live Phase 7 work; they work unchanged with
  the parameter off, because `p_coarse` is then not elaborated):
  `rtl/h264/eval/pnr.sh`, `rtl/top/area.sh`,
  `formal/handoff/make_package.sh`. A build with `ME_COARSE = 1` must add
  `p/p_coarse.v` there.
- **Combining with Q2 (`todo/odd-mv`)**: expect conflicts in `p_me.v`
  (the parameter list and ports; the declarations of the candidate, ring
  and eval-counter registers; the picker; `P_C2`, `P_RW` and the ring
  issue, where `ME_RING` changes the same arrays), in `p_s1.v` and
  `h264_core.v` (parameter lists, the `p_me` / `p_s1` instances), in the
  two harnesses, `run.py`, `build_core.sh` and the three `test_p_*.py` /
  `test_core.py`. `p_coarse.v`, `test_p_coarse.py` and the model's
  coarse functions are separate. The ME budget when both are on:
  Q2 +4, this +8.

### Benches (Icarus, cocotb; `H264_BUILD_ROOT=build/h264/cocotb_q1`)

| Bench | Parameter | Result |
|---|---|---|
| `p_coarse` (new, `test_p_coarse.py`) | — | 1/1: 300 random pictures, 24,120 probes (all 561 MVs seen), 13,560 MVs, gmv checked at every picture start |
| `p_coarse` | `BUG=1`, `BUG=2` | fail, as they must (vote; probe step) |
| `p_me` | default | 3/3; go → done mean 61.3 / 72.3 (sequences / QCIF), max 82 |
| `p_me` | `COARSE=1` | 3/3, evaluations bit-exact with the model; mean 66.2 / 78.3, max 90; 3–13 evaluations per MB |
| `p_me` | `COARSE=1 BUG=6` | fails 3/3 (gmv de-duplicated) |
| `p_s1` | default | 3/3 (`t3_coarse` does nothing); mb_go → record mean 113.1 in `t2_cycles` |
| `p_s1` | `COARSE=1` | 3/3; `t2_cycles` mean 117.7. `t3_coarse`: a pan by a probe MV, found by the probe in P picture 1 (5 MBs) and spread by gmv (15 MBs, 8 of them before the probe's MB) |
| `p_s1` | `COARSE=1 CO_BUG=2`, `CO_BUG=3` | fail (probe step; gmv never valid) |
| `p_s1` | `COARSE=1 CO_BUG=1`, `ME_BUG=6` | **pass**: these two change no record in the `p_s1` sequences; `p_coarse` and `p_me` catch them |
| `core` | default | 9/9 (`t9_coarse` does nothing) |
| `core` | `ME_COARSE=1` | 9/9: NALs byte-exact with the model, recon exact, ffmpeg decode == recon, including `t9_coarse` |

The `p_me` and `p_s1` default benches and `p_me COARSE=1` were run again
after the last RTL edit (the 3-bit picker index); `p_s1 COARSE=1` and the
`core` benches ran before it. With `COARSE = 1` that edit changes
nothing (`PW = 4` as before).

### Core regression and cycles (Verilator, `regress.py --quick --profile new`)

| Run | Result |
|---|---|
| parameter off, `--ab` master's RTL (final RTL) | 54/54 pass: identical streams, recon and FRAME lines (bytes, cycles) |
| `-GME_COARSE=1` | 54/54 pass (ffmpeg decode == recon); 11 of 104 P frames differ in size from today's |

Whole-MB cycles per MB (frame cycles / MBs):

| Case | Today | `ME_COARSE=1` |
|---|---:|---:|
| quick regression, 104 P frames, 20,664 MBs | 131.61 | 134.56 (+2.95) |
| … worst single P frame | | +7.99 |
| quick regression, I frames | 146.12 | 146.12 |
| 1080p minecraft QP 26, P frames 1 / 2 | 125.45 / 126.24 | 127.63 / 130.25 |
| 1080p crowd_run QP 26, P frames 1 / 2 | 125.40 / 125.90 | 128.68 / 132.80 |

The 1080p runs are I + 2 P whole frames on the Verilator core
(`cycles_1080p.txt`); both parameter-on streams decode to the recon. P
frame 2 costs more than P frame 1 because gmv only exists from the
second P picture on.

Why it costs: `p_s1` starts the decision when both the ME and the intra
costs are in. ME go → done is 6 + 4 per evaluation + 16 per phase, so
74 cycles at 9 evaluations (the mean is 9 to 10). In these runs that is
already the later of the two, so each added evaluation adds its 4 cycles
to the MB.

## Not measured

- BD-rate on whole 1080p frames and on more than 10 frames (the model
  takes 4 ms per MB). The crops are 12 % of the frame each.
- The RTL's BD-rate (`eval_6b.py`). The RTL is bit-exact with the model
  in the benches; the regression checks conformance.
- Real clips with a camera pan beyond ±2 pel per picture: the step 9 set
  has none. Pan results are synthetic or a panned still frame.
- A 1920×1088 synthetic pan in the model (the texture generator did not
  finish in 38 CPU minutes; 960×544 was run instead).
- Place and route, Fmax (nextpnr is out of scope here). The path numbers
  are yosys `ltp`.
- `psad`, a second probe, the histogram, `dec4`, `probe_all` and the
  cycle-neutral variant in RTL: model or estimate only.
- The parameter-on core together with Q2's `ODD_MV`.

## Slot-sharing RTL and the default (2026-12-13, branch `todo/me-combined`)

The cycle-neutral variant was built as slot sharing (gmv in the
co-located candidate's slot when that is empty, the probe in a ring slot,
the two slots swapped per MB) and is now part of the default
(`ODD_MV = 1`, `ME_RING = 2`, `ME_COARSE = 1`). Results, cycles and area:
`docs/todo-me-combined.md`, "Final state"; design and checks:
`docs/todo-me-HANDOVER.md`.
