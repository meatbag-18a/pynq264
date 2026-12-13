# Handover: odd MVs + two-cross ring + coarse search (branch `todo/me-combined`)

Written 2026-12-13 by the Q1 agent when it was told to stop. Worktree:
`build/wt_todo_me` of the main checkout. Nothing here is merged into
master or pushed. Background: `docs/todo-q1-coarse-me.md` (coarse search
study, phases 1–2 of the model work), `docs/todo-q2-odd-mv.md` (odd MVs),
`docs/todo-me-combined.md` (the merge; its tables describe the FIRST
coarse scheme, which this branch has since replaced).

## The user's decision

- The design default becomes **`ODD_MV = 1`, `ME_RING = 2` (c1c2, the
  ±1 cross plus the ±2 cross), `ME_COARSE = 1`** (coarse search by slot
  sharing, "z1s").
- **All parameters off must stay identical to master's RTL** (streams,
  recon, per-frame cycles): `regress.py --quick --profile new --ab`.
- `ODD_MV = 1` + c1c2 with the coarse search off stays a tested option
  (conformant).
- The coarse search must not cost whole-MB cycles: cycles/MB not higher
  than the same build without it, and the final default not higher than
  today's master (regression mean, and the 1080p P-frame cases).
- The default change is its own, last commit.

## State of the model and the RTL

Model: `sim/h264/models/me.py`. `me.COARSE_RTL` = `dict(zc=True,
gmv="vote", probe=1, vote_sat=63, probe_step1=True)` is what the RTL
builds; with odd MVs add `probe_all=True` and `even_only=False,
pattern="r1" | "c1c2" | "r1c2"` (`pseq.coarse_of(dut, name, odd)` does
that for the benches). `me.COARSE_V1` is the first scheme (two extra
evaluations), kept for the study only.

| Parameter (`h264_core` / `p_s1`, `p_me`) | Default now | Effect |
|---|---|---|
| `ODD_MV` / `ODD` | 0 | any integer MV, bilinear chroma MC, `p_refwin` `ODDX` |
| `ME_RING` / `RING` | 1 in `h264_core` and the two harnesses, 0 in `p_s1` / `p_me` | with `ODD`: 1 r1 (±1 ring), 2 c1c2, 3 r1c2 (12 points) |
| `ME_COARSE` / `COARSE` | 0 | coarse search, slot sharing (below) |

Coarse search as built (`p_coarse.v`, `p_me.v` `COARSE = 1`):
- **gmv**: dominant non-zero MV of the previous P picture. Majority vote
  in `p_coarse` (MV 7 + 6 bit, count 6 bit saturating at 63). In `p_me`
  it takes the **co-located candidate's slot (6) when the MB has no
  co-located MV**; it is rounded, clipped and de-duplicated there. If it
  survives the de-duplication (`gsv`), one ring point is not evaluated.
- **probe**: `p_coarse` counters hold the MV itself, x −32…32 and y
  −16…16, stepping by 2 (`ALL = 1`, i.e. `ODD`: by 1) per P MB and
  wrapping; 561 (2,145) MBs cover every MV once. It advances on
  `me_done` (`adv`), so `prb_*` holds while `p_me` uses it at `P_RW`.
  The probe **takes the place of one ring point**; outside the search
  area it is dropped (not clipped).
- **Which ring points are given up** (`me.ZC_SLOTS`, `p_me` localparams
  `PS`, `GS`; indices into the ring in evaluation order). In even P MBs
  the probe sits in slot PS and a surviving gmv removes slot GS; **in odd
  P MBs the two are swapped** (`prb_alt` from `p_coarse`, toggles per
  `adv`; model `CoarseState.mbn`), so no point is missing in every MB.

  | Ring | PS | GS | Why |
  |---|---|---|---|
  | even ±2 ring (`ODD = 0`) | 7 = (+2, +2) | 0 = (−2, −2) | last / first |
  | r1 (`RING = 1`) | 7 = (+1, +1) | 0 = (−1, −1) | last / first |
  | c1c2 (`RING = 2`) | 6 = (0, +1) | 1 = (0, −1) | keeps all four ±2 points (the reach) |
  | r1c2 (`RING = 3`) | 10 = (+1, +1) | 1 = (−1, −1) | keeps the ±2 points; **not measured in the model** |

  Model evidence for c1c2 (BD-rate against today's even search; step 9 =
  24×16-MB crops of crowd_run / minecraft; real pan = 32×20-MB crop):

  | c1c2 + coarse, slots | crowd_run | minecraft | real pan | crowd_run frame panned (0, −4): intra % per P picture |
  |---|---:|---:|---:|---|
  | coarse off | −21.6 % | −4.8 % | −6.4 % | 6, 6, 6, 6, 6 |
  | fixed (0, 1) / (0, −1) | −18.2 % | −2.9 % | −26.0 % | 6, 6, 6, 6, 6 |
  | fixed (1, 0) / (−1, 0) | −21.5 % | −4.8 % | −20.6 % | |
  | fixed (0, 2) / (0, −2) | −21.6 % | −4.1 % | −26.1 % | 97, 6, 6, 6, 6 |
  | (0, 2) / (0, −2) swapped per MB | −21.6 % | −4.3 % | −26.0 % | 16, 6, 6, 6, 6 |
  | **(0, 1) / (0, −1) swapped per MB (chosen)** | **−21.3 %** | **−4.4 %** | **−26.0 %** | 6, 6, 6, 6, 6 |

- No extra candidate slot, ring slot or evaluation: an MB evaluates at
  most what it does without the coarse search.

`p_me` `BUG` values: 1 ties to the later eval, 2 no de-dup, 3 ring points
clipped not dropped, 5 and 6 current-MB row copies (Q2), **7 (COARSE):
the ring point is evaluated although gmv was**. `p_coarse` `BUG`: 1 vote
replaces at count 1, 2 y counter wraps one step early, 3 gmv never valid.
`p_s1` passes them as `ME_BUG`, `CO_BUG`.

## Commits

| Commit | Content | Tested |
|---|---|---|
| ac5f524, 05cfc80 | slot sharing with FIXED slots (last / first), small `p_coarse` | **everything in the "05cfc80" column below** |
| next | `gsv` taken from `todo[6]` one cycle after `P_C3` (no blocking temporary); per-ring slots | `p_me` matrix passed (see below); nothing else |
| last (WIP) | slots swapped per MB (`prb_alt`), model `zc_slots()` / `xc_alt`, bench drives `prb_alt` | see "Status" for what had run when this was written |

## Status of every check

"05cfc80" = fixed-slot RTL, r1 only with ODD. "tip" = the last commit
(swapped slots). **Everything at "tip" except the lines marked PASSED
must be (re)run**; the 05cfc80 results show what to expect.

| Check | 05cfc80 | tip |
|---|---|---|
| `p_coarse` (ALL = 0 / 1) | PASSED 1/1, 1/1 | PASSED 1/1, 1/1 (with the `prb_alt` check) |
| `p_coarse` BUG=1, BUG=2 | caught | PASSED: BUG=1 and BUG=2 caught (b4.log) |
| `p_me` default | PASSED 3/3 | PASSED 3/3 |
| `p_me` COARSE=1 | PASSED 3/3 | PASSED 3/3 |
| `p_me` ODD=1 RING=1 COARSE=1 | PASSED 3/3 | PASSED 3/3 |
| `p_me` ODD=1 RING=2 COARSE=1 | PASSED 3/3 (fixed per-ring slots, commit before tip) | PASSED 3/3 |
| `p_me` ODD=1 RING=2 without COARSE, RING=3 COARSE=1 | PASSED 3/3 each (commit before tip) | PASSED 3/3 each |
| `p_me` COARSE=1 BUG=7 (c1c2) | caught 3/3 (commit before tip) | caught 3/3 |
| `p_s1` default, COARSE=1, ODD=1 RING=1 COARSE=1 | PASSED 3/3 each | PASSED 3/3 each (`build/h264/coarse/log/b4.log`) |
| `p_s1` ODD=1 RING=2 with and without COARSE | NOT RUN | PASSED 3/3 each |
| `p_s1` COARSE=1 CO_BUG=3 | caught | PASSED: caught (2 of 3 fail), also with ODD=1 RING=2 |
| `p_s1` COARSE=1 CO_BUG=2, ME_BUG=7 | **not caught** (they change no record in `p_s1`'s sequences; `p_coarse` / `p_me` catch them). Wanted: a `p_coarse` BUG the `p_s1` bench catches, e.g. BUG 4 = probe x resets to −30 | `p_coarse` BUG=4 added (x wraps to −32 + step): caught by `p_coarse`, **not caught** by `p_s1` (COARSE=1, and ODD=1 RING=2 COARSE=1: 0 of 3 fail; the probe that differs never wins in the bench pictures). `p_s1` ODD=1 RING=2 COARSE=1 ME_BUG=7: **caught** (1 of 3 fail). `build/h264/coarse/log/b6.log` |
| `core` default, ME_COARSE=1, ODD_MV=1 ME_RING=1 ME_COARSE=1 | PASSED 9/9 each | default PASSED 9/9 (`log/b5.log`); ME_COARSE=1 PASSED 9/9 |
| `core` ODD_MV=1 ME_RING=2 with and without ME_COARSE | NOT RUN | PASSED 9/9 each |
| regression 0/0 `--ab` master | PASSED 54/54 identical, 136.11 cycles/MB | PASSED 54/54 identical, 136.11 (`build/h264/vl_t_00`, data `regress_t_00_tip.json`) |
| regression ODD r1, coarse off, `--ab` the merge's build | PASSED 54/54 identical, 135.16 | NOT RUN |
| regression 0/1 (even + coarse) | PASSED 54/54 conformant; 135.99 = −0.12 against 0/0 (per case −1.38 … +0.11) | NOT RUN |
| regression ODD r1 + coarse | PASSED 54/54 conformant; 135.03 = −0.13 against ODD r1 (per case −0.46 … +0.05) | NOT RUN |
| regression ODD c1c2, coarse off / on | NOT RUN | PASSED 54/54 conformant each. c0 (off) 135.09 = −1.02 vs all-off (per case −4.50 … +2.36, 3 cases slower); c1 (on) 134.99 = −1.12 vs all-off/master (per case −4.69 … +1.84, 1 case slower: 047_minecraft_208x120_qp16, +1.84); c1 vs c0 −0.09 (−0.53 … +0.09) |
| regression 0/1 (even + coarse) at tip | | PASSED 54/54 conformant; 136.01 = −0.10 vs all-off (−0.85 … +0.23) |
| 1080p P-frame cycles (minecraft, crowd_run, QP 26, I + 2 P) | NOT RUN with any slot-sharing build. Master: 125.45 / 126.24 and 125.40 / 125.90 cycles/MB for P frames 1 / 2 | master re-run: same (125.45 / 126.24, 125.40 / 125.90). **c1 (the planned default): minecraft 125.68 / 126.78 (+0.23 / +0.54), crowd_run 128.30 / 128.75 (+2.90 / +2.85): SLOWER than master**; decode == recon, ffmpeg silent. Fewer intra MBs (crowd_run P1 1,521 vs 1,871), the inter MBs cost more. Logs `build/h264/p1080/*.log`. Attribution: c0 (c1c2, coarse off) minecraft 125.82 / 127.29, crowd_run 128.77 / 129.05 (+3.37 / +3.15): the odd-MV search is what costs; even + coarse (01) 125.38 / 126.15, 125.24 / 125.79 (−0.07 … −0.16, faster than master). Per the user's rule the default change is NOT made |
| yosys `p_me` LUT / FF / ltp, 0/0, 0/1, ODD r1 off, on | 1,099 / 1,831 / 12; 1,151 / 1,849 / 12; 891 / 1,835 / 12; 939 / 1,853 / 12 (merge: 1,086; 1,197; 868; 993) | NOT RUN |
| yosys `p_coarse` ALL = 0 / 1 | 42 / 48 / 6 and 46 / 48 / 6 (merge: 62 / 59 / 8, 65 / 61 / 8) | NOT RUN (one more FF, `prb_alt`) |
| yosys `p_s1`, 0/0, 0/1, ODD r1 off, on | 2,026 / 2,848 / **14**; 2,132 / 2,916 / 14; 2,099 / 2,923 / 13; 2,196 / 2,986 / 14 (merge: 2,032 / 13; 2,157 / 13; 2,095 / 13; 2,218 / 13) | NOT RUN |
| yosys with `RING = 2` | NOT RUN | DONE, table below |

Notes:
- **`p_s1` ltp 14 against 13** at 05cfc80, also with everything off. The
  path is `u_me.todo` → picker → `ly_x` adder, logic this work did not
  change; standalone `p_me` stays 12. 05cfc80 assigned `todo` through a
  blocking temporary; the commit after it restores `todo <=
  dedup(present)` exactly as on the merge. Re-run `s1_00` first: if it
  is 13 again the cause was the temporary, otherwise it is ABC noise and
  needs a look (the gate says ltp no worse).
- The whole `p_me` matrix passed at the tip
  (`build/h264/coarse/log/b3.log`, script `build/h264/coarse/b3.sh`).
- LUT against master for the final default is not known yet: the merge
  measured `p_refwin` + `p_s1` = 5,097 on master, 4,319 at 0/0, 4,961
  with ODD r1.

Model numbers so far (QP 26 for the pans; BD-rate PSNR-Y against today's
even search; the coarse rows of r1 / c1x2 / even are with FIXED slots,
`*_zfix` in the data; c1c2 + coarse is the chosen swapped variant):

| Search | (−4, 2) pan intra % | (10, 6) | (−5, 3) | real pan clip | step 9 crops mean (crowd_run / minecraft / old_town) |
|---|---:|---:|---:|---:|---|
| today | 11.8 | 99.9 | 100 | 0 | 0 |
| today + coarse (fixed slots) | 9.0 | 13.4 | 99.6 | −13.7 % | +0.0 % (−0.0 / +0.2 / −0.1) |
| ODD r1 | 99.1 | 100 | 99.8 | +24.3 % | −8.4 % (−21.6 / −3.4 / −0.2) |
| ODD r1 + coarse (fixed slots) | 46.4 | 25.2 | 40.3 | −9.8 % | −8.3 % |
| ODD c1c2 | 45.0 | 100 | 99.9 | −6.4 % | −8.9 % (−21.6 / −4.8 / −0.3) |
| **ODD c1c2 + coarse (final default)** | **12.9** | 25.2 with fixed slots; swapped NOT RUN | 40.4 with fixed slots; swapped NOT RUN | **−26.0 %** | crowd_run −21.3 %, minecraft −4.4 %; old_town NOT RUN |

All model streams decode in ffmpeg equal to the reconstruction. Odd
probes need 2,145 MBs per scan: the 510-MB pan pictures start late (the
(10, 6) pan: 100, 64, then 9 % intra per picture); 1080p has 3.8 scans
per picture.

## Remaining steps, in order, with commands

Every command from the worktree root after
`source /home/user/projects/fpga-video-mirror/pynq/env.sh`. Set
`export H264_BUILD_ROOT=build/h264/cocotb_q1b
TMPDIR=$PWD/build/tmp_me`. `LOCK=/home/user/projects/fpga-video-mirror/build/todo_heavy.lock`.
Helper scripts of this work are in `build/h264/coarse/` (not in git):
`b1.sh`, `b2.sh`, `b3.sh` (bench and regression chains), `syn.sh`
(yosys), `q*.sh` (model runs); read them before reuse, they are short.

1. **Block benches at tip** (Icarus, no lock needed, 1–3 min each),
   from `sim/h264`:
   - `python3 run.py p_coarse p_me p_s1`
   - `CO_ALL=1 python3 run_variant.py p_coarse ALL=1 --expect-pass`
   - `python3 run_variant.py p_me COARSE=1 --expect-pass`
   - `ME_ODD=c1c2 python3 run_variant.py p_me ODD=1 RING=2 COARSE=1 --expect-pass`
     (also `RING=2` alone; `ME_ODD=r1 … RING=1 COARSE=1`;
     `ME_ODD=r1c2 … RING=3 COARSE=1`)
   - `python3 run_variant.py p_s1 COARSE=1 --expect-pass`;
     `PS1_ODD=c1c2 python3 run_variant.py p_s1 ODD=1 RING=2 COARSE=1 --expect-pass`;
     the same without `COARSE=1`; `PS1_ODD=r1 … RING=1 COARSE=1`.
   - Broken variants (exit status 0 = the bench failed, as wanted):
     `python3 run_variant.py p_coarse BUG=1` (and 2);
     `ME_ODD=c1c2 python3 run_variant.py p_me ODD=1 RING=2 COARSE=1 BUG=7`;
     `python3 run_variant.py p_s1 COARSE=1 CO_BUG=3`.
   - `p_s1`'s `t3_coarse` and `core`'s `t9_coarse` use
     `pseq.probe_pan`; if one says "does not exercise" / "void", the
     probe pan no longer suits the bench picture: adjust `probe_pan`,
     not the RTL.
2. **Core benches** (Icarus, 4–6 min each, take the lock):
   `flock $LOCK python3 run.py core`;
   `CORE_ODD=c1c2 flock $LOCK python3 run_variant.py core ODD_MV=1 ME_RING=2 ME_COARSE=1 --expect-pass`;
   the same without `ME_COARSE=1`; `python3 run_variant.py core ME_COARSE=1 --expect-pass`.
3. **Verilator builds** (about 3 min and 370 MB each, under the lock,
   only with ≥ 1.2 GB available):
   `VL_ARGS="<args>" OUT=build/h264/vl_z_<n> flock $LOCK sim/h264/verilator/build_core.sh`
   with `<args>` empty (00), `-GME_COARSE=1` (01), `-GODD_MV=1
   -GME_RING=2` (c0), `-GODD_MV=1 -GME_RING=2 -GME_COARSE=1` (c1).
   Master's binary:
   `/home/user/projects/fpga-video-mirror/build/wt_todo_q1/build/h264/master_src/build/h264/vl_core_q1_master/tb_core`
   (built from `git archive master`; rebuild it the same way if gone).
4. **Regressions** (1–2 min each when the VM is idle, 15 when not; under
   the lock): `python3 sim/hardh264/regress.py --quick --profile new
   --tb build/h264/vl_z_00/tb_core --ab <master tb_core> --name z_00`
   must say 54/54; then `--tb …vl_z_01…`, `c0`, `c1` without `--ab`.
   Cycles: `build/h264/regress/<name>/results.json`, per case
   `sum(clk2) / (MBs × frames)`; compare case by case (mean, min, max)
   c1 against 00 (the claim), c1 against c0, 01 against 00.
5. **1080p P-frame cycles** (3–4 min per run, under the lock): make
   `<clip>_1088.yuv` (3 frames, padded to 1088 lines by edge
   replication) from `build/wt_todo_q1/build/h264/coarse/src/<clip>.yuv`
   (the padding script is in `docs/todo-q1-coarse-me.md`'s history:
   commit f8aac79 message and `cycles_1080p.txt`), then
   `TB_IDR_INTERVAL=10 TB_SEED=1 TB_GAP_MAX=0 build/h264/vl_z_c1/tb_core
   1920 1088 3 26 0 in.yuv out.264 rec.yuv`; the `FRAME` lines give
   cycles; divide by 8,160. Compare with master's figures in the table
   above. Check decode == recon with `sim/hardh264/h264hdr.py 1920 1080
   --num-ref-frames 1 --deblocking-off` + the stream through ffmpeg.
6. **yosys** per block (`sim/h264/tools/odd_mv/synth.sh TOP TAG
   "PARAM=VAL …" FILES`, under the lock; `p_me` 1 min, `p_s1` 3 min):
   `p_me` and `p_s1` at 0/0, `COARSE=1`, `ODD=1 RING=2`, `ODD=1 RING=2
   COARSE=1`; `p_coarse` `ALL=0/1`; master's blocks via `RTL_DIR`. The
   `.ys` files of the merge are in `build/h264/odd_mv/synth/me_*.ys`.
7. **Model numbers for the final default** (`sim/h264/tools/coarse_me/coarse.py`,
   configs `base`, `c1c2`, `c1c2_z`; 4 ms per MB, no lock):
   `clips --crop 24:20:24:16 --cfg c1c2_z --clips old_town`;
   `pans --only pan_m4_2,pan_10_6,pan_odd_m5_3,cut_pan --cfg c1c2_z`;
   `pans --frames 6 --clip-pan=crowd_run:-5,3 --cfg c1c2_z`; optional:
   `z` and `r1_z` (swapped slots) for the other rings; then `bd base …
   --crop …`. Sources are symlinked from `build/wt_todo_q1`.
8. Update `docs/todo-me-combined.md` (its coarse rows are the first
   scheme) and `docs/todo-q1-coarse-me.md` (add the slot-sharing RTL
   results); copy logs to `docs/phases/data/me-combined/coarse-z/`.
9. **Default change, its own last commit.** Places where a default is
   set or implied:
   - `rtl/h264/h264_core.v`: `ODD_MV = 0`, `ME_RING = 1`, `ME_COARSE = 0`
     → 1, 2, 1. (`p_s1`, `p_me`, `p_mc`, `p_refwin` keep their own
     defaults of 0; `h264_core` passes its values down. `p_s1` /
     `p_me` have `RING = 0`.)
   - `sim/h264/tb/me_tb.v`, `p_s1_tb.v`: `ODD = 0`, `RING = 1`,
     `COARSE = 0`; `sim/h264/tb/refwin_tb.v`: `ODDX = 0`.
   - `sim/h264/test_core.py` (`CORE_ODD` env → model pattern; make it
     follow the DUT's parameters or default to `c1c2` + coarse),
     `test_p_me.py` (`ME_ODD`), `test_p_s1.py` (`PS1_ODD`),
     `test_p_coarse.py` (`CO_ALL`), `pseq.coarse_of`.
   - `sim/h264/verilator/build_core.sh` (no `-G` = the default; the
     "identical to master" build then needs `-GODD_MV=0 -GME_COARSE=0`),
     `sim/hardh264/regress.py` (profile `new` takes whatever binary it
     is given), `sim/h264/eval_6b.py`.
   - `rtl/h264/eval/pnr.sh`, `rtl/top/area.sh`,
     `formal/handoff/make_package.sh` (file lists; they synthesise the
     core's defaults), and any top that instantiates `h264_core`
     (`grep -rn "h264_core" rtl/top`).
   - `sim/h264/models/me.py`: `MeParams()` defaults are the even search;
     `COARSE_RTL` is the coarse scheme.
   After it: all four gates again (all-off `--ab` master with explicit
   `-GODD_MV=0 -GME_COARSE=0`; default conformant; cycles; benches).

Yosys at the tip (`build/h264/coarse/syn2.sh`, data `coarse-z/synth_tip.txt`;
_m = master's RTL; 00 all off, 01 even + coarse, c0 ODD c1c2, c1 ODD c1c2 + coarse;
LUT / FF / ltp):

| Block | master | 00 | 01 | c0 | c1 |
|---|---|---|---|---|---|
| `p_me` | 1,093 / 1,831 / 12 | 1,082 / 1,831 / 12 | 1,180 / 1,866 / 12 | 931 / 1,863 / 11 | 1,013 / 1,882 / 12 |
| `p_s1` | 2,050 / 2,846 / 13 | 2,026 / 2,848 / 13 | 2,156 / 2,937 / **15** | 2,135 / 2,951 / 13 | 2,268 / 3,019 / 13 |
| `p_refwin` | 3,047 / 3,418 / 12 | 2,287 / 3,424 / 12 | = 00 | 2,866 / 3,444 / 12 (ODDX) | = c0 |
| `p_coarse` | | | 43 / 49 / 6 | | 42 / 49 / 6 (ALL) |

`p_refwin` + `p_s1`: master 5,097; 00 4,313 (−784); c1 5,134 (+37).
The `p_s1` 14-vs-13 point of 05cfc80 is gone at 00 and c1 (13), but **01
(even + coarse) reads 15**: `u_me.todo_r` → picker → `py` mux → the
3-input `ly_y` add (maccmap, 3 CARRY4). Not fixed yet; candidate fix: a
register `{my, 4'd0} + 4 q` so `ly_y` is a 2-input add (bit-exact).

## Progress of the second agent (2026-12-13, from 08:45)

Commits after 8894ebc: a643faa (`p_coarse` BUG 4, BUG = 0 unchanged),
then handover updates. Everything in the table above marked PASSED at
"tip" was run by this agent or the first.

Running in the background when last written (09:12), all in
`build/h264/coarse/` (scripts not in git, logs in `log/`):
- `heavy.sh` → `log/heavy.log`: Verilator builds `build/h264/vl_t_{00,01,c0,c1}`
  (00 from 8894ebc, the others from a643faa: same logic), then regressions
  `t_00 --ab master`, `t_c1`, `t_c0`, `t_01` (results in
  `build/h264/regress/t_*/results.json`; cycles with
  `python3 build/h264/coarse/tools/cyc.py build/h264/regress/t_00/results.json build/h264/regress/t_c1/results.json`),
  then 1080p (`build/h264/p1080/run1080.sh NAME TB` for master, c1, c0:
  padded inputs `build/h264/p1080/*_1088.yuv`, logs `build/h264/p1080/<clip>_<name>.log`,
  prints decode==recon and cycles/MB per frame), then yosys
  (`syn2.sh`: tags `y_*` in `build/h264/odd_mv/synth/`, master blocks from
  `build/h264/master_now/rtl/h264` = `git archive master`, which has the same
  `rtl/h264` as master's Verilator binary).
- `b5.sh` → `log/b5.log`: core benches (default, c1c2 + coarse, c1c2,
  even + coarse), each under the lock.
If they died: rerun the script; each step is independent.

Model numbers for the final default (c1c2_z, swapped slots; QP 26 pans;
BD-rate PSNR-Y against `base`), run 08:50 (`log/q5_*.log`, data appended to
`build/h264/coarse/{clips,pans}.jsonl`):
- step 9 crops: crowd_run −21.3 %, minecraft −4.4 %, old_town −0.3 %,
  mean −8.7 % (c1c2 without coarse: −21.6 / −4.8 / −0.3, mean −8.9 %);
  real pan −26.0 % (c1c2: −6.4 %).
- pans, intra %: (−4, 2) 12.9; (10, 6) 25.2 [100, 64, 9, …];
  (−5, 3) 40.4 [100, 100, 99, 20, 9, …]; cut_pan 67.6
  [100, 64, 9, 9, 100, 100, 100, 100, 27]; crowd_run frame panned (−5, 3)
  47.1 [99, 99, 20, 9, 9].

Planned for the default-change commit (not started): benches derive the
pattern from the DUT's parameters via `cocotb.top` (helper in `pseq`,
env variables only cross-checked), harness defaults ODD=1 RING=2
COARSE=1 / ODDX=1, `h264_core` 1/2/1, comments in `build_core.sh`.

### Default change made (f2cd132) — checks after it

User's decision (2026-12-13): the ~3 cycles/MB extra on crowd_run 1080p
P frames are acceptable (1080p60 group-average target stays 71.67 MHz,
margin ~10 % → ~8 %). Default commit f2cd132 changed: `h264_core.v`
(1 / 2 / 1), `me_tb.v`, `p_s1_tb.v` (ODD 1, RING 2, COARSE 1),
`refwin_tb.v` (ODDX 1), `pseq.py` (`odd_of`: pattern from the DUT's
parameters), `test_core.py`, `test_p_me.py`, `test_p_s1.py`,
`test_p_coarse.py`, `test_p_refwin.py` (env variables only cross-check),
`build_core.sh` comments. Not changed (nothing to change): `regress.py`,
`eval_6b.py` (take any binary), `pnr.sh`, `area.sh`, `make_package.sh`
(file lists already have `p_coarse.v`; they synthesise the defaults),
`mode_a_draft_top.v` / `h264_core_timing_top.v` (no parameter overrides,
ports do not depend on the parameters), `me.MeParams()` (kept as the
even search for the study tools).

**Results after it (all PASSED, 12:35–12:48):**
- Block benches at the new defaults (`run.py p_coarse p_me p_s1 p_refwin`):
  1/1, 3/3, 3/3, 2/2; all off (`p_me ODD=0 COARSE=0`, `p_s1 ODD=0
  COARSE=0`, `p_refwin ODDX=0`): 3/3, 3/3, 2/2; `p_me BUG=7` caught (3 of
  3 fail); `ME_ODD=r1` against the c1c2 harness stops with the
  cross-check error. Simulated times equal those of the same
  configurations before the change.
- `core` at the default: 9/9.
- Regression `vl_d00` (`-GODD_MV=0 -GME_COARSE=0`) `--ab` master: 54/54
  identical, 136.11 cycles/MB. `vl_d` (no `-G`) `--ab vl_t_c1`: 54/54
  identical (streams, recon, FRAME lines), so the default build is the
  one measured as c1: 134.99 cycles/MB.
- Data: `coarse-z/regress_d*_default_commit.json`.

Not done / open: master's traced run for the per-stage cycle comparison
(master's `build_core.sh` ignores `VFLAGS`; add `-DME_TRACE` via
`VL_ARGS` in `build/h264/trace/run.sh`); `p_s1` ltp 15 with even +
coarse (not the default; fix idea in "Yosys at the tip"); `p_coarse`
BUG 4 not caught by the `p_s1` bench; r1c2 + coarse not measured in the
model.

Scripts/logs of these checks (in `build/h264/coarse/log/`): `b7.sh` → `b7.log`
(block benches at the new defaults and all off), `heavy2.sh` →
`heavy2.log` (Verilator `vl_d` default and `vl_d00` all off; regression
`d00 --ab master` and `d --ab vl_t_c1`; core bench at the default).

## Pitfalls

- **Icarus**: a function that reads module signals other than its
  arguments, used in a continuous assignment (`wire x = f(arg)`), is not
  re-evaluated when those signals change. `dedup()` reads `cx` / `cy`:
  call it only inside clocked blocks.
- **Heavy jobs** (Verilator build, regression, yosys, core bench) under
  `flock $LOCK`, `nice -n 19`, and only with ≥ 1.2 GB in `free -m`
  "available". The lock is not FIFO; another agent's 50-minute job can
  hold it. Never run nextpnr.
- **/tmp is a 1 GB tmpfs and is often full**: set `TMPDIR` to a
  directory under the worktree's `build/`.
- The harness blocks a foreground `sleep N` followed by other commands;
  use `until <test>; do sleep 20; done` in a background command.
- `pkill -f pattern` / `pgrep -f` match your own shell's command line;
  kill by PID.
- Editing RTL while a chained build runs gives mixed builds; wait.
- yosys LUT counts move by ±10–20 between equivalent descriptions;
  compare like with like and check ltp per block.
- `p_me` samples `gmv_*` at `go` and `prb_*` / `prb_alt` at `P_RW`:
  benches must hold the probe until `done`.
- The probe counters, the vote and `prb_alt` live from reset over
  pictures and sequences; a pipeline abort (`prst`) resets them. Benches
  keep one `me.CoarseState` per DUT reset.
- With `ODD_MV = 1` and the coarse search **off**, pans are worse than
  today (table above): r1 clearly, c1c2 on diagonal pans.

## Where things are

- RTL: `rtl/h264/p/p_me.v`, `p_coarse.v`, `p_s1.v`, `rtl/h264/h264_core.v`.
- Model: `sim/h264/models/me.py` (`CoarseState`, `coarse_candidates`,
  `zc_slots`, `ZC_SLOTS`, `decide_p_mb`). Benches: `sim/h264/test_p_coarse.py`,
  `test_p_me.py`, `test_p_s1.py`, `test_core.py`, `pseq.py`.
- Study tools: `sim/h264/tools/coarse_me/` (`coarse.py list` shows the
  configurations; `*_zfix`, `c1c2_zA/B/C/F` are the fixed-slot variants).
- Data: `docs/phases/data/me-combined/coarse-z/` (model `pans.jsonl`,
  `clips.jsonl`; regression summaries, bench log and synthesis numbers
  of 05cfc80), `docs/phases/data/q1-coarse-me/` (phase 1, on
  `todo/coarse-me`, tip e596ed2).
- The real pan clip: `build/wt_todo_q1/build/h264/coarse/yt/` and
  `…/src/pan_real.yuv` (URL and commands in `docs/todo-q1-coarse-me.md`
  on `todo/coarse-me`).
