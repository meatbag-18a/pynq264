# Video half (`rtl/fe/`, `fe_video`): handover of the area pass (2026-12-13)

For the agent that continues. Context: `docs/frontend-interface.md` (the boundary, binding),
`docs/phases/data/fe/video-half.md` (design, verification, results draft), the module
header comments in `rtl/fe/*.v`. LUTs are the scarce resource; the coordinator's target
was `fe_video` flat at or under ~1,100 LUT, pixel-domain depth ≤ ~8 cells, FCLK0 ≤ ~12.

## State

HEAD of the area pass: see `git log --oneline -- rtl/fe` (steps "fe area pass 1" and
"fe area pass 2", then this handover commit). Working tree clean in `rtl/fe`, `sim/fe`,
`docs/phases/data/fe`.

yosys (`rtl/fe/syn.sh`, `synth_xilinx -flatten -abc9`, each block alone; depth = `ltp`
after deleting flip-flops, RAMs and DSPs: LUT, CARRY4 and MUXF count one cell each):

| block | LUT before → after | FF before → after | RAMB36 eq. | DSP | depth before → after | changed in |
|---|---|---|---|---:|---|---|
| `fe_frame` | 207 → 141 | 261 → 233 | 0 | 0 | 11 → 6 | pass 2 |
| `fe_csc` | 223 → 110 | 249 → 376 | 0 → 0.5 | 9 | 7 → 7 | pass 2 |
| `fe_ds` | 93 → 93 | 113 → 113 | 0.5 | 0 | 6 → 6 | – |
| `fe_pack` | 301 → 102 | 382 → 194 | 0 | 0 | 5 → 5 | pass 1 |
| `fe_afifo` (each of two) | 80 → 82 | 103 → 103 | 1.0 | 0 | 6 → 6 | pass 1 (`more` output) |
| `fe_inwr` | 675 → 405 | 803 → 220 | 0 | 0 | 12 → 12 | pass 1 |
| **`fe_video` flat** | **1,729 → 1,106** | **2,117 → 1,445** | **2.5 → 3.0** | **9** | 12 → 12 | |
| A5 budget | ~860 | ~890 | 2.5 | 9 | | |

("Before" = commit `a9aab49`, run with the fixed depth measurement. Only one synthesis was
run after both passes, so the split between pass 1 and pass 2 is per block, as in the last
column, not per commit for the flat number.)

**Depth per clock domain: measured** (same run). The only combinational paths that cross
block boundaries are `fe_pack` ↔ FIFO write sides (pixel) and FIFO read sides ↔ `fe_inwr`
(FCLK0); `syn.sh` builds two wrappers for them:
- pixel clock: `fe_frame` 6, `fe_csc` 7, `fe_ds` 6, `fe_dom_px` (`fe_pack` + both FIFO
  write sides) **8**: at the ≤ 8 target.
- FCLK0: `fe_dom_ps` (both FIFO read sides + `fe_inwr`) **12**: at the ≤ 12 target, no
  margin. It was 12 before the pass as well.
- These are cell counts, not timing: a CARRY4 counts like a LUT. No P&R was run (never
  run nextpnr here).

What the two passes did:
1. **Pass 1** (`fe_inwr`, `fe_pack`, `fe_afifo`): no data registers anywhere. `fe_pack`
   pushes entries straight from its shift registers in the clock of the completing sample
   (header data only in the chroma FIFO's header entry). `fe_inwr` drives W data from the
   FIFO heads, keeps one 23-bit address register per stream (stepped at each issue, high
   address bits as `hi0` / `hi1`), writes the last row's copies as 1-beat bursts with the
   entry held at the FIFO head, reads the hand-off queue straight from LUT RAM, and
   issues a luma burst only when both entries are in the FIFO (`fe_afifo.more`).
2. **Pass 2** (`fe_csc`, `fe_frame`): the 12 coefficient sets are a 256 × 32 block-RAM ROM
   (`fe_csc_coef.vh`, generated), shifted into the coefficient registers between frames;
   `fe_frame` captures only when the right set is loaded. Frame period = saturating count
   of PTS ticks (no 33-bit subtract); line / row checks against precomputed indices.

Behaviour changes inside the boundary's rules (DDR contents and `frm_*` unchanged):
- The last row's luma copies are 1-beat bursts (1080p: 3,360 bursts for the last line
  instead of 2,280); the vertical blanking must cover that drain. With the DDR model at 40 %
  stalls and 12 padding rows an 8-line blanking overflowed the luma FIFO; the bench
  `wide_backpressure` now uses 25 lines (1080p has 45).
- `frm_*` come straight from LUT RAM (not registered).
- A header mismatch between the two FIFOs is no longer checked (`fe_err[3]` still covers
  count errors and a header inside a frame).
- After a format change the coefficient reload takes ~30 clocks in blanking; the first
  frame after a format change was already skipped.

## Continuation log (second agent, 2026-12-13; newest first)

**Update (later):** `ae2c3c9` commits `fe_afifo` (full run on a39581c + afifo: 46/46
tests, `build/fe/fullC.out`; all 24 broken-variant runs caught, `build/fe/bugsC.out`).
Flat `fe_video` at ae2c3c9: 1,096 LUT, 1,421 FF, depth 11 (the flat FCLK0 path is
`h_vpad` -> `16 vpad` subtractions as carry chains -> step -> 23-bit adder;
`build/fe/synB/`). Uncommitted in `rtl/fe/fe_inwr.v`: the vpad-dependent last-row
steps as small tables. A first version with 17-bit tables (synC): flat depth 9, FCLK0
(`fe_dom_ps`) 9, but flat 1,128 LUT (+32); the version in the tree now has narrow tables
(only the varying bits), `inwr` 9/9; synthesis queued -> `build/fe/synD.out`. Decide by
LUT vs depth (target FCLK0 <= 10 with margin); then run `drain video_ovf video` and the
inwr `--bugs` (10 11 12 13 14 19) on it before committing. `video-half.md` is partly
updated (uncommitted: drain table, benches, broken variants).

**State at `a39581c`** (+ uncommitted `rtl/fe/fe_afifo.v`, see below):
- Area-pass RTL `9e5d020`: all 44 tests passed (`build/fe/all2.out`, video 10/10).
- `a39581c`: `fe_err[3]` restored as a header-tag check (`fe_pack` 2-bit frame tag in
  bits 57:56 of both headers; `fe_inwr` compares in F_IDLE, mismatch -> err_frame,
  pend_disc, nothing written, the stream that is behind drops its frame = self-resync;
  bench `inwr.fifo_desync`, BUG 19). FCLK0 depth 12 -> 10 (MB counters count down,
  `l_eol` / `c_eol` registered; the 12-path was `h_mbw - 1` -> eol compare -> `l_step`
  -> 23-bit adder). `fe_inwr` 405 -> 408 LUT, 220 -> 214 FF (`build/fe/synA/`).
  Benches on it: pack 5/5, inwr 9/9, video 10/10, video_ovf 1/1, drain 1/1.
- BUG 7 had stopped being caught: with the fault the damaged frames were still cut by
  the next frame start (stall lasted past the frame end). `video_ovf` now has a phase with
  short stalls (15 of 40 us) and checks `fe_err == 2` (no bit 3): BUG 7 -> fe_err 10, caught.
- Drain bench `sim/fe/run.py drain` (table in the log, `build/fe/drain2.out`): 40 %
  AW/W stalls, B 0-30: 1080p60 drain 107 us vs 669 us blanking (7.2 of 45 lines),
  1080p50 106 vs 805, 720p60 / 576p50 / 480p60 < 1 us (no row padding: 720, 576, 480 are
  multiples of 16). Stress B 30-60 (logged only): 1080p60 is latency bound already on
  ordinary rows (8 outstanding / ~45 clocks), FIFO fill grows to 951 before the last row:
  a steady-state throughput limit of MAXO = 8, not the drain.
- frm_* = one LUT-RAM read (RAM32M) from the registered `q_r`: depth 1 to the port
  (syn.sh deletes RAM32M so ltp does not show it); not registered again.
- Uncommitted: `rtl/fe/fe_afifo.v` read side compares Gray pointers (`more = wg2 !=
  rgray`, no `wptr_r`, flush loads `g2b(wg2)`): afifo 6/6, BUG 8 / 9 caught.
- Running: `build/fe/fullC.sh` (all benches -> `build/fe/fullC.out`, then all
  `--bugs` -> `build/fe/bugsC.out`; each ends with `done`). Synthesis of the tree with
  the afifo change queued under the lock: `build/fe/synB.out` (-> `build/fe/synB/`,
  blocks fe_afifo fe_dom_ps fe_dom_px fe_video; ends with `done`).
- Next: if fullC and bugsC pass, commit `fe_afifo.v`; update `video-half.md` with synB
  numbers, the drain table, tests (46: + inwr.fifo_desync, + drain), 24 broken-variant runs.
  Scripts: `build/fe/syn_any.sh` (= syn.sh with SYN_SRC / SYN_OUT), `build/fe/heavy.sh
  SRC OUT blocks` (waits for lock and memory).

## Benches re-run

| after | re-run, result |
|---|---|
| pass 1 | `pack` 5/5, `inwr` 8/8; `video`: `rgb_small`, `axi_error_and_disable`, `formats_full`, `wide_1080_timing`, `buffers_drop_release`, `mode_change_and_loss`, `unsupported` pass, `wide_backpressure` after its blanking change; `video_ovf` 1/1 |
| pass 2 | `csc` 5/5 (one test added: `reload_rules`), `frame` 5/5; `video`: `rgb_small`, `frame_rate` |
| pass 2, full run `sim/fe/run.py` | **all 44 tests pass** in one run on the final RTL (`afifo` 6, `csc` 5, `ds` 4, `frame` 5, `pack` 5, `inwr` 8, `video` 10, `video_ovf` 1; result lines in `build/fe/all2.out`) |
| broken variants after the passes | **not re-run.** Must be: `sim/fe/run.py --bugs` (23 runs). BUG 17 changed meaning (PTS one tick early instead of "at vsync"); BUG 10 / 11 / 12 / 13 / 14 were re-implemented in the new `fe_inwr`, BUG 6 / 7 in the new `fe_pack`. |

Test count is now 44 (43 + `csc.reload_rules`).

## Remaining ideas, by expected saving

| idea | est. saving | risk |
|---|---|---|
| `fe_inwr` (405 LUT): the two step multiplexers (`l_step`, `c_step`) and the 23-bit adders: derive the last-row steps from a per-frame register instead of combinationally from `h_vpad`; share one adder between the streams (only one issues per clock) | 40–70 LUT | medium: the adder then sits behind the stream mux on the FCLK0 path that is already 12 deep |
| `fe_inwr`: `hp_awaddr` as a registered copy of one shared address path; drop the 8-bit `*_mby` / `*_mbx` equality compares by counting down | 20–40 LUT | low |
| `fe_csc` (110 LUT, 376 FF): the 162 + 96 coefficient flip-flops are not absorbed into the DSP48E1 B / C registers (they have a clock enable for the shift load). Loading through the DSP's own BREG with CEB, or a refresh without enable, could drop ~250 FF; LUTs hardly change | ~0 LUT, ~250 FF | medium (yosys `xilinx_dsp` inference rules) |
| `fe_csc`: 4:2:2 unpack (two 13-bit adders, look-ahead muxes) is most of the remaining LUTs; the interpolation could use the DSP pre-adder | 20–30 LUT | medium (inference) |
| `fe_frame` (141 LUT): compare only {interlaced, v_active, h_active} instead of all 53 mode bits; derive `hdr_mbw` / `hdr_mbh` / `hdr_vpad` in `fe_inwr` from a 25-bit size instead of 20 registered bits | 15–25 LUT | low, but the first changes when a frame counts as "mode changed" (blanking-only changes would no longer skip frames) |
| `fe_afifo` ×2 (82 each): one Gray-to-binary instead of two per side by comparing in Gray for `more` / empty | 10–20 LUT each | low; CDC code, re-run `afifo` and the `BUG` 8 / 9 variants |
| `fe_pack` (102 LUT): the 3:1 chroma data mux (header / Cb / Cr) is 64 LUTs; putting the header into a first Cb/Cr-style pair through the shift registers removes it | ~50 LUT | medium (framing logic is intricate; `pack` bench is strict) |
| Bring FCLK0 depth under 12: register the issue decision (`iss_l` / `iss_c`) | – (costs ~10 FF) | costs one clock per burst: measured 3.03 clocks per 16 pixels against 10.77 available |

## Commands

```
cd /home/user/projects/fpga-video-mirror && source pynq/env.sh     # every shell
sim/fe/run.py                      # all 8 benches, 44 tests; builds in build/fe/cocotb/<bench>/
sim/fe/run.py csc frame            # some benches
BENCH_TESTS='rgb_small|frame_rate' sim/fe/run.py video    # test filter (regex)
sim/fe/run.py --bugs               # 23 broken-variant runs, each must FAIL its bench
sim/fe/run.py --bugs 10 11         # some
sim/fe/check_model.py              # model against float64 and ffmpeg
python3 rtl/fe/gen_csc.py --check  # fe_csc_coef.vh up to date (rewrite: without --check)
flock build/todo_heavy.lock nice -n 19 rtl/fe/syn.sh          # all blocks; build/fe/syn/
flock build/todo_heavy.lock nice -n 19 rtl/fe/syn.sh fe_inwr fe_dom_ps
```

Run everything at `nice -n 19`. Times on this VM (2 vCPUs shared with other agents, so
2–4× longer when it is busy): block benches seconds each (`frame` ~40 s); `video` 15–25
minutes of CPU (the two `wide_*` tests ~5 min each); `video_ovf` ~1.5 min; `--bugs`
~15–20 min; `syn.sh` all blocks ~5 min once it has the lock, and the lock queue has been
up to 80 minutes (other agents hold it for long simulations). Never run nextpnr.

## Invariants

- **DDR contents bit-exact** with `sim/fe/models/fe_model.py` (every `video` / `inwr` test
  compares byte for byte). Do not change the model to make a test pass.
- **The boundary** of `docs/frontend-interface.md`: ports of `fe_video`, hand-off /
  release / drop rules, `fe_err` bits, `frm_flags`. Ask the coordinator before touching it.
- **master must build and pass at every commit**: the encoder half's whole-PL bench
  (`sim/enc/run.py pl`) compiles `rtl/fe` from the tree, including `fe_csc_coef.vh` through
  the include path `rtl/fe`. Edit in a scratch copy (e.g. `build/fe/wip/`) while a bench of
  yours or theirs may be building.
- Commit by explicit path only; never `git add -A` (other agents have uncommitted work).
  Do not edit `rtl/enc`, `sim/enc`, `rtl/top`, `rtl/ps7`, `rtl/h264`, `rtl/hdmi/top`.
- Every fault in `sim/fe/run.py` `BUGS` must stay caught; a `BUG` parameter that no longer
  maps onto the code must be re-implemented, not dropped.

## Pitfalls met

- yosys rejects `output reg a = 1'b0, b = 1'b0` in an ANSI port list (one port per
  declaration when it has an initial value). Icarus accepts it, so lint with yosys.
- `ltp -noff` does not know the Xilinx flip-flops; `syn.sh` deletes them first.
- cocotb: a read right after `await RisingEdge` returns the value the edge sampled.
- `fe_pack` / `fe_afifo` outputs carry X in don't-care bits (header and terminator data);
  benches convert with `xint()` in `test_pack.py`.
- A pause in the bench's raster costs frames: `rx_mode_detect` then reports a different
  `v_total` and (twice) `interlaced`; `fe_frame` wants two equal modes. Use `send()` (no
  pause) between checks and `finish()` once at the end (`test_video.py`).
- Tests of one cocotb module share the simulation: state of a failed test leaks into the
  next (it set `fe_err[2]` once). Re-run a suspicious failure alone with `BENCH_TESTS`.
- Shell `sleep` returns early in this environment; `timeout N tail -f /dev/null` waits.
- Piping a bench through `cut` or `tail` hides progress until the end; use
  `grep --line-buffered` into a file.
- The reload of `fe_csc` must be gated by `hold` itself, not only by the quiet counter
  (found by `csc.reload_rules`).
