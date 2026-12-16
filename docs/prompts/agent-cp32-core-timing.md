# Brief: clk_core limits for cp32 (sub-agent, 2026-12-16)

You are a sub-agent of the orchestrator ("main") of the fpga-video-mirror project
(`/home/user/projects/fpga-video-mirror`): HDMI 1080p60 passthrough plus H.264 capture on a PYNQ-Z1
(XC7Z020), open toolchain only (yosys → nextpnr-xilinx fork → Project X-Ray), no Linux on the board.
This brief is meant to be enough to start; read only the line ranges named here unless a finding needs more.
`CLAUDE.md` (hard rules, ~70 lines) is the only file to read in full.

## Goal

Raise the **routed** `clk_core` (H.264 core + encoder half, target 71.67 MHz; PLAN allows down to 63.31) to
**80 MHz or more** with margin, by fixing the clock's worst paths **without worsening congestion or
routability**. The design just routed for the first time on this netlist at 72.33 MHz. Your output is a new
synthesised netlist `build/areafix/cp32_dsp` (+ any floorplan plan change); the orchestrator packages it
for the user's host, which places and routes it. You cannot place or route the full design yourself.

## The state you start from

- Netlist `build/areafix/cp30_dsp` (master 48ef0bd for rtl/h264; rtl/fe at 756b754 with the input range
  override b2eafb6, which must stay). The same netlist is cp31's.
- Floorplan **plan D93** (`rtl/h264/eval/floorplan/plans.py`: `B` lines ~29–40, `C` 41, `D93` 49; `plan.py
  --args D93` prints the nextpnr options). Placer: `--placer-heap-beta 0.5 -o heap-patience=15 -o
  lut-density=0.72`, capture region `b.`/`fe.` at x 119–183, y 0–103 (plus `ps.cap.` there).
- **cp31 E7** (host, results `build/results-cp31/`): placement P7 (D93, random seed) routed to 0 overused
  wires in 53 iterations. Routed: clk_core **72.33**, clk_px 167.76, clk_sys 132.59, tclk_g 462.32, aclk 103.19.
  P7 after placement: clk_core 79.47 (routing cost 9 % overall, but 22 % on the path below).

### The limiting paths (all measured; data in `build/cp31_core/`)

1. **Routed limit of E7, 13.82 ns (72.33 MHz), 11.16 ns of it routing**: `enc.nalwr.sent_w[7]` (57,34) →
   (57,96) 29-bit subtract `avail = alloc_w - sent_w` (carry chain at x 57, y 92–96) → (73,28) the compare
   `big = avail >= aroom` (`enc_nalwr.v:176`) → (92,65) → (92,69) `issue` → (57,29) CE of the AW registers
   (`enc_nalwr.v:165–195`). Hops of 62, 80, 56 and 75 tiles: `enc.nalwr` has **no floorplan region**, so its
   cells are scattered (one P7 hop went through x 128, inside the capture rectangle). P7's estimate for this
   path was 88.1 MHz; routing made it 72.3. Same shape as the FCLK0 limit fixed in `cap_audio` by **e5b22ed**
   (avail / fl kept as registers instead of two 29-bit subtractors in front of big / flush / issue): read
   that commit's diff first.
2. **P7's placement limit, 79.47 MHz** (routed below 13.82 ns in E7, so not E7's limit, but it decides the
   placement estimate and costs long wires): `enc.core.r_w` (h264_core.v:576–582, frame-constant MB width) →
   `wpl = div3(2*mb_width + 2)` in `p_refwin.v:131` (`div3` = `v * 171 >> 9`, line 118), mapped by yosys to a
   **DSP48E1 with no registers**; yosys moved `wpl`'s register into the A registers of the five `l1_lq * wpl`
   DSPs (`p_refwin.v:387`) and the write path's (`:291`). The multiplier DSP and a second one (`ctr3 =
   div3(c0_y[9:3])`, `p_refwin.v:513`) get **no region label** (their names start `$flatten\enc.\core.\u_win.`,
   their nets go to `enc.core` registers / other DSPs; see `build/floorplan/chk_D93_cp30_dsp/labels.tsv`,
   label `-`). Unconstrained, they sat in the far corner (X147–158, Y109–155) in cp29, cp30 and cp31, 142–162
   tiles from their sinks. Moving them by hand into u_win's DSP column (X68Y88/98) took P7 to 88.14.
3. Next, from P7's placement estimates (`build/cp31_core/P7core2_map.tsv`, rank, slack vs 13.953 ns,
   start file:line / net → end file:line / net; hops in `P7core2_hops.txt`, same rank numbers):
   - `enc.core.u_p.c4` (`p_s1.v:184–191`, latched intra costs) → `p_pdec.v:76–85` (`dmvx/dmvy/dskip/dinter`):
     90.4 MHz, 12 hops;
   - `enc.core.u_wr.b_n` (`p_recwr.v:95`, `b_n <= a_y * fw + a_x`) → `s2_ipred.v:861–913` (`kdn`, `outs`,
     `lgen`, `done_gen`, `Rc`): 92.2 MHz, 10–12 hops;
   - `u_x.co_issued` (`s2_xform.v:187`) → `u_q.qd_p` (`s2_quant.v:106`): 97.3.
4. **cp29 E5's routed limit** (the v0.1 bitstream, 74.88 MHz): `enc.feeder.st[0]` (`enc_feeder.v:48`) → 6 LUT
   levels through the core's combinational `pix_ready` (`h264_core.v:204`: `in_run ? (s2_sp_ready && s1a_ok)
   : sync_drop`) and back → CE of the feeder's registers; 12.06 of 13.35 ns routing, cells at x 53–63, y
   42–105. `enc.feeder` has no region either. Likely to return once 1 is fixed.

Also unregioned in D93: `enc.recwr` (enc_axiwr), `enc.refrd` (enc_axird), `enc.regs`/`enc.regif` (FCLK0 side),
`enc.core.` top-level registers (`r_w` etc.), `enc.idx`. Instance names: `rtl/enc/enc_top.v` lines 108–235.
cp30 E6 (a D93 placement that failed to route) had `enc.regs.ra` among its most overused nets.

## What to do (order is a suggestion; use your judgement)

- **Item 1 (must)**: break `enc_nalwr`'s subtract→compare→issue chain with registered state (e5b22ed's
  pattern), keeping the AXI behaviour (bursts never cross 128 bytes, ≤ 8 outstanding, flush at close) and
  throughput adequate (one burst per few clocks is plenty: NAL data ≤ 240 Mb/s).
- **Item 2 (must)**: make sure no DSP / BRAM of a regioned block is left unlabelled. Options: an RTL change in
  `p_refwin.v` (e.g. compute `wpl` from the local `fw` one clock after `start`, or keep the div3 multiplies
  off DSPs with `(* use_dsp = "no" *)` if yosys honours it here, or a registered stage), and/or a region
  option that covers the `$flatten\enc.\core.\u_win.` names (the region matcher takes the longest matching
  name prefix; a prefix with backslashes is passed literally through `run.sh`; check that it works with
  `check.sh`). Check `p_refwin`'s timing of `wpl` / `ctr3` uses before adding a clock of latency.
- **Item 3 (should)**: floorplan regions for the unregioned encoder blocks (at least `enc.nalwr.` and
  `enc.feeder.`; consider `enc.recwr.`, `enc.refrd.`, `enc.core.` top-level). Where: near their partners (the
  HP ports are on the PS7 at the left edge, the PS block occupies x 0–~55, y 0–~100 and has no CLBs; the core
  blocks are in D93's rectangles). Use the P7 placement (`build/results-cp31/out/P7/placed.json`, cell →
  `NEXTPNR_BEL "X<x>Y<y>/..."`) to see where each block landed and what it talks to. Add a new plan in
  `plans.py` (e.g. `D93e`; don't change `D93`), run `plan.py` capacity checks.
- **Item 4 (if budget allows)**: the 90–92 MHz paths of point 3 and the feeder / `pix_ready` loop of point 4,
  with a register stage or copies where cycle behaviour allows.

## Rules (from the user and the project; don't break them)

**Timing / area**
- A timing fix **never deepens logic**: judge per endpoint with `rtl/h264/eval/fanout/wsta.py <cells_sim.v>
  <netlist.json> [N] [regex]` (cells' `specify` delays, no routing; `DUMP=file` writes all endpoints;
  cp30's dump is `build/areafix/cp30_dsp/wsta_dump.json`, its summary `wsta.txt`; `+/xilinx/cells_sim.v` is
  under yosys's share dir: `pynq/opt/share/yosys/xilinx/cells_sim.v`). abc9 remaps unchanged logic by
  ±2 levels / a few hundred ps between runs: compare per endpoint, and run a control synth if unsure.
  `rtl/enc/syn/depth.py` gives per-domain LUT depth for the encoder half.
- Area work keeps critical and near-critical paths no slower. Small LUT/FF increases for registers and
  copies are fine (timing before area, decision D9); large ones are not: the die is ~65 % LUT positions and
  routability is density-limited. Keep each region ≤ ~70 % LUT-full, BRAM/DSP ≥ 15 % spare (plan.py checks).
- Floorplan rules learned: every core block gets a region (unconstrained logic is pulled apart); don't nest
  a small region in a big one of a different rectangle; **don't overlap two dense regions** (plan B's
  P-cluster / u_x overlap held the last 700 overused wires); overlapping on a BRAM column only is fine.
- Routing is 60–80 % of every critical path: distance and fanout matter more than logic depth.

**Must not be undone** (each looks removable; don't, unless a route shows the same timing): yosys
`opt_merge` merges identical flip-flops (`keep` doesn't stop it), so copies are FDRE primitives under
`SYNTHESIS` or registers with a different D function producing the same sequence:
- `p_refwin`: `p_refwin_rep` FDRE copies of the write-stage address/data per BRAM group and of `{l5_m, l5_y2}`
  per output row; `l4_s` copies per row bank (the flat per-word select, not a shift operator: +257 LUT);
- `s2_ldc_rep` copies of `hcol`/`hrow`/`rnd`; `s1_intra` `win[2]` copies per block column (`win2_k`);
- `p_me` current-MB store in four banks with per-bank address copies (`ly_tag_rep`, `s1_row_rep`), `p_mc` `sl`
  copies; `s2_ipred` `lseq[0]` copies, `kpar` in LUT-RAM with a stored top-sum;
- `h264_coefbuf` registered `mi_ready`, two copies of `ir`; capture-side control copies (`ld_c`, `rc_c`,
  `se_c`, per-subpacket `pkt_valid`); `fe_video` `vrst_f` (D = `vrst_cnt != 31`);
- pipeline stages: `h264_cavlc` analysis stage and the V-stage two-entry skid (ready seen upstream is
  `!x_valid`, a register); `s2_inv` registered candidate set; `s1_intra` decision registers; `s2_ldc` 4-wide
  DC Hadamard; `s2_quant` Qs and Db stages (Db in the DSP P register); `rx_lane_align` eye map in LUT-RAM read
  one clock ahead (passthrough: needs the lane-align equivalence bench to touch); `edid_proxy` one-hot `mst`,
  registered compares; `fe_frame` registered frame decision; audio decoder extra tap stage;
- carry-chain cuts (`s1_sad64` pair sums, `s2_inv` clip bit tests, `p_me` clip bit tests, `h264_mbwriter` nC
  average); `s1_sad64` SAD_DSP stage 3 as two `keep` row-pair sums; `h264_mbwriter` topmem read in S_REC into
  the BRAM latch and copied in S_CTX; `cap_audio` avail/fl registers (e5b22ed); `enc_top` counters with one
  synchronous clear each; `p_refwin` ROWBANK order.
Details: `docs/prompts/orchestrator-HANDOVER.md` §4.2 (lines ~266–337) if you need one.

**Gates (run them; report the numbers)**
- `rtl/enc` changes: `source pynq/env.sh; sim/enc/run.py nalwr feeder` (and whatever bench covers the file),
  then `sim/enc/run.py pl` and `enc_core core_ref` (slow: under `flock build/todo_heavy.lock`), plus the
  matching broken variants (`sim/enc/broken.py`, `BENCH_DEFINES=ENC_BUG_...`) must still be caught. Add a
  broken variant for new logic where cheap.
- `rtl/h264` changes: the targeted bench in `sim/h264/run.py` (e.g. `p_refwin`/`p_s1`/`p_recwr`/`s2_ipred`
  benches, plus their `BUG` variants), then the core regression `sim/hardh264/regress.py --quick --profile new
  --ab`: **54/54, NAL bytes and reconstruction identical**; cycle counts identical, or report the delta
  (extra cycles are accepted only within the 1080p60 margin: requirement 62.9 MHz group average vs the
  71.67 target).
- Region changes: `rtl/h264/eval/floorplan/check.sh <plan> cp32_dsp` (nextpnr up to region matching only,
  seconds; allowed on the VM; it reads `build/areafix/<netlist>/top.json`) and show from its `labels.tsv`
  that no DSP48E1 / RAMB of a regioned block is unlabelled; `plan.py` capacity check.
- Whole-top synthesis at the end: commit first (rtl/h264 is taken from **HEAD** by `git archive`; rtl/enc,
  rtl/fe, rtl/hdmi, rtl/ps7, rtl/top from the working tree), then
  `flock build/todo_heavy.lock env TOP=mode_a_top OUT=build/areafix/cp32_dsp STAGE=synth CORE_DEFS='-DSAD_DSP
  -DPACC_DSP' TMPDIR=$PWD/build/tmp rtl/top/area.sh` (~4–7 min alone, MemAvailable ≥ 2 GB), then
  `cat constraints/pynq_z1_hdmi.xdc rtl/top/pynq_z1_mode_a.xdc > build/areafix/cp32_dsp/top.xdc`. Check
  `synth.rev` names your commit and is not dirty. Compare `synth.stat` cell counts with cp30_dsp's, and
  wsta per endpoint (DUMP) against `build/areafix/cp30_dsp/wsta_dump.json`.

**VM and git**
- The VM has 2 vCPUs and ~5.8 GB and has OOM-crashed twice: **one heavy process at a time** (yosys,
  nextpnr, Verilator, the regression, slow cocotb benches) under `flock build/todo_heavy.lock`, `nice -n 19`,
  MemAvailable ≥ 1.5 GB (2 GB for synthesis). **Never place or route the core or the full design on the VM**
  (hours); nextpnr only via `check.sh`. `/tmp` is a 1 GB tmpfs: scratch under `build/` (`TMPDIR`). Shell
  `sleep` returns early (use `timeout N tail -f /dev/null`). `rm -rf "${VAR:?}"/...` (a hook blocks the bare
  form). Don't `source pynq/install.sh`.
- Commit by explicit path on master (`git add <paths>`, never `-A`), small checkpoint commits as you go
  (limits can stop you without warning), messages ending with
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never push, never rename/delete branches.
- Files you may edit: `rtl/enc/*`, `rtl/h264/**` (core RTL), `sim/enc/*`, `sim/h264/*` benches,
  `rtl/h264/eval/floorplan/plans.py` (a new plan only). Don't edit `rtl/top/`, `rtl/ps7/`, `rtl/hdmi/`,
  `rtl/fe/` (ask main), nor `docs/phases/07-results.md`, `docs/prompts/*`, `docs/pnr-tips.md`, `PLAN.md`,
  `CLAUDE.md`, `vendor/`, `pynq/`, anything under `build/handoff/`. Write your results to
  `docs/phases/data/cp32-core-timing.md` (new file) and commit it.
- The orchestrator may run short heavy jobs (bitstreams) under the same lock; just wait on the lock.

## Report (your final message, for main)

Per item: what you changed (commit hashes, files, line ranges), why it shortens the routed path, the
per-endpoint wsta numbers before → after for the affected endpoints and the netlist's worst `enc`/`core`
endpoints, LUT/FF/DSP/BRAM deltas (synth.stat), the gates you ran with their results (pass counts, cycle
deltas), the plan name and its region options (the exact `-o region=` strings for the package), check.sh's
unlabelled-cell result, and what you did not do or could not verify. Say "not run" rather than guess;
don't claim anything you didn't run.
