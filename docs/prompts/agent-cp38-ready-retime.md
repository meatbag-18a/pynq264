# Brief: retime the s2_ipred → s2_xform ready path (sub-agent, 2026-12-17)

You are a sub-agent of the orchestrator ("main") of the fpga-video-mirror project
(`/home/user/projects/fpga-video-mirror`): HDMI 1080p60 passthrough plus H.264 capture on a PYNQ-Z1
(XC7Z020), open toolchain only (yosys → nextpnr-xilinx fork → Project X-Ray), no Linux on the board.
This brief is meant to be enough to start; read only the line ranges named here unless a finding needs more.
`CLAUDE.md` (hard rules, ~70 lines) is the only file to read in full.

## Goal

Cut the **routed clk_core limit** of the first routed mode A image with HDMI OUT on BUFIO/BUFR (cp37 R25:
clk_core **73.17 MHz**, target 71.43, now timed at 76.92 = PLL 1000 / 13) by breaking the combinational
ready path below with a register stage, **without changing the encoder's output** (NAL bytes and
reconstruction bit-identical) and without deepening any other endpoint. Your output is a synthesised netlist
`build/areafix/cp38r_dsp` that main packages for the user's host (`cp38`, job "PR": plan D93j, R25's
recipe). You cannot place or route the full design yourself.

## The state you start from

- Master HEAD (rtl/h264 = the CAVLC option A RTL, b01fdb5's core). Netlist `build/areafix/cp36_dsp`
  (`synth.rev`: `mode_a_top, rtl/h264 from b01fdb5, FE_STANDIN=- STATUS_GP0=1, CORE_DEFS='-DSAD_DSP -DPACC_DSP'
  DIAG=2 MMCM_BW=default`). cp36's placement Pof (`build/results-cp36/out/Pof/placed.json`, cell →
  `NEXTPNR_BEL "X<x>Y<y>/..."`) is the one R25 routed; floorplan plan **D93j**
  (`rtl/h264/eval/floorplan/plan.py --args-all D93j`; plans in `plans.py`).
- **R25's clk_core critical path** (`build/results-cp37/out/R25/pnr.log`, the last "Critical path report
  for clock 'b.clk_core'"): 13.67 ns, **11.25 ns routing**, 11 LUTs:
  `enc.core.u_ip.out_blk[0]` (`s2_ipred.v:100`, register at :982/:989, X106 Y105) → s2_xform's `in_ready`
  (`s2_xform.v:39`, driven by the instance at :82; the comment at `s2_ipred.v:982` says "s2_xform's in_ready
  looks at in_blk") → back into s2_ipred as `out_ready` (`s2_ipred.v:97`; `adv = !out_valid || out_ready`
  :804, `p0_free` :805, `pb_free` :939, `pn_row` :944 …) → … → the address of the BRAM `enc.core.u_p.u_mc.lm`
  (ADDRARDADDRU9, X93 Y46). Hops: Y105 → Y89 → Y110 → Y108 → Y77 → Y109 → Y113 → Y121 → Y117 → Y111 → Y92 →
  Y46: it ping-pongs between u_ip's region (X58–118, Y105–156) and u_x's (X93–118, Y10–104) / the P-cluster
  (X58–97, Y0–124). Wiring: `h264_core.v:437–480` (x_valid/x_ready/x_blk between u_ip and u_x).
- After placement Pof estimated clk_core 80.55; routing cost ~7 MHz, almost all on such multi-region loops.

## What to do (order is a suggestion; use your judgement)

1. **Trace the path exactly** at RTL level (s2_xform's in_ready as a function of in_blk and its slot state;
   how out_ready reaches the u_mc `lm` address; which side the loop closes on). Get the per-endpoint picture
   with wsta (below) on cp36_dsp for the u_mc `lm` address endpoints and the s2_ipred/s2_xform endpoints.
2. **Break it with a register** where it costs nothing in behaviour: e.g. a registered `in_ready` in
   s2_xform computed one clock ahead from state (+ a skid entry if needed, as `h264_coefbuf`'s registered
   `mi_ready` or `h264_cavlc`'s V-stage two-entry skid, where the ready seen upstream is a register), or a
   skid buffer on the x_* interface so `out_ready` into s2_ipred is a flop. Whatever the form: the loop
   u_ip → u_x → u_ip → u_mc must no longer be combinational, and the s2_ipred side must not grow a new
   long path to the `lm` address.
3. **Cycle cost**: report it; a few cycles per MB are acceptable only within the 1080p60 margin (check with
   the regression's cycle report; the requirement is ~62.9 MHz group average vs 71.43). Ideal: no extra
   cycles (skid keeps full throughput).
4. If the next-worst clk_core endpoints (wsta, or the place_metrics in `build/results-cp36/out/Pof/` if any)
   show a cheap sibling of the same shape, you may fix it too; say so. Don't start unrelated work.

## Rules (from the user and the project; don't break them)

**Timing / area**
- A timing fix **never deepens logic**: judge per endpoint with `rtl/h264/eval/fanout/wsta.py <cells_sim.v>
  <netlist.json> [N] [regex]` (`DUMP=file` writes all endpoints; `cells_sim.v` =
  `pynq/opt/share/yosys/xilinx/cells_sim.v`). Make cp36_dsp's dump first if none exists
  (`build/areafix/cp36_dsp/wsta_dump.json`). abc9 remaps unchanged logic by ±2 levels between runs: compare per
  endpoint; run a control synth if unsure.
- Area: small LUT/FF increases for registers and skid entries are fine; the die is ~68 % LUT positions and
  routability is density-limited, so keep it small (report synth.stat deltas). Don't touch the floorplan
  unless the change moves logic between regions (then a new plan `D93k` in `plans.py`, never edit `D93j`,
  and run `check.sh` + `audit.py`).
- **Must not be undone**: `docs/prompts/orchestrator-HANDOVER.md` §4.2 (lines ~383–455) lists the copies,
  stages and cuts that look removable but are not; in this area in particular the `s2_ipred` `lseq[0]`
  copies, `kpar` in LUT-RAM, `s2_inv` registered candidate set, `s2_ldc_rep` copies, `s2_quant` Qs/Db
  stages, `h264_coefbuf` registered `mi_ready`, the `p_mc` `sl` copies.

**Gates (run them; report the numbers)**
- Targeted: `source pynq/env.sh; sim/h264/run.py` benches for the files you touch (`test_s2_ipred.py`,
  `test_s2_xform.py`, and their `BUG` variants: `sim/h264/ipred_broken.py`, `sim/h264/s2_broken.py`), then
  `test_core.py` / `sim/h264/run.py core` (see `sim/h264/README.md`). Add a BUG variant for the new stage
  where cheap (e.g. the registered ready one clock late) and show it is caught.
- Core regression: `sim/hardh264/regress.py --quick --profile new --ab` → **54/54, NAL bytes and
  reconstruction identical**; cycle counts identical or the delta reported.
- Whole-top synthesis at the end: commit first (rtl/h264 is taken from **HEAD** by `git archive`), then
  `build/heavy.sh nice -n 19 env TOP=mode_a_top OUT=build/areafix/cp38r_dsp STAGE=synth CORE_DEFS='-DSAD_DSP
  -DPACC_DSP' DIAG=2 TMPDIR=$PWD/build/tmp rtl/top/area.sh` (~4–7 min), then
  `cat constraints/pynq_z1_hdmi.xdc rtl/top/pynq_z1_mode_a.xdc > build/areafix/cp38r_dsp/top.xdc`. Check
  `synth.rev` names your commit, has `DIAG=2` and both CORE_DEFS, and is not dirty. Compare `synth.stat` with
  cp36_dsp's and wsta per endpoint (DUMP) with cp36_dsp's.
- `rtl/h264/eval/floorplan/check.sh D93j cp38r_dsp` with `BIN=build/nextpnr-cp35/obj/nextpnr-himbaechel
  DB=build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin` (region matching only, seconds) and
  `rtl/h264/eval/floorplan/audit.py` (see its header): no DSP/BRAM of a regioned block unlabelled.

**VM and git**
- The VM has 2 vCPUs and ~7.7 GB and has OOM-crashed before: every heavy job (yosys, Verilator, the
  regression, slow cocotb benches, check.sh) via `build/heavy.sh nice -n 19 <cmd>` (two slots; the second only
  with ≥ 2.5 GB free). **Never place or route the core or the full design on the VM.** `/tmp` is a 1 GB tmpfs:
  scratch under `build/` (`TMPDIR`). Shell `sleep` returns early (use `timeout N tail -f /dev/null`).
  `rm -rf "${VAR:?}"/...` (a hook blocks the bare form). Don't `source pynq/install.sh`.
- Work in the main checkout on **master**. Commit by explicit path (`git add <paths>`, never `-A`; main edits
  docs and handoff scripts on master at the same time), small checkpoint commits as you go, messages ending
  with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never push, never rename/delete branches.
- Files you may edit: `rtl/h264/**` (core RTL), `sim/h264/*`, `sim/hardh264/*` benches,
  `rtl/h264/eval/floorplan/plans.py` (a new plan only). Not: `rtl/top/`, `rtl/ps7/`, `rtl/hdmi/`, `rtl/fe/`,
  `rtl/enc/` (ask main), `docs/phases/07-results.md`, `docs/prompts/*`, `docs/pnr-tips.md`, `PLAN.md`,
  `CLAUDE.md`, `vendor/`, `pynq/`, anything under `build/handoff/`. Write your results to
  `docs/phases/data/cp38-ready-retime.md` (new file) and commit it.

## Report (your final message, for main)

What you changed (commit hashes, files, line ranges) and why the routed loop is gone; per-endpoint wsta
before → after for the affected endpoints and the netlist's worst `enc.core` endpoints; LUT/FF/DSP/BRAM
deltas; the gates with their results (pass counts, cycle deltas, BUG variants caught); the netlist path
and its `synth.rev`; check.sh/audit.py results and the plan to use (D93j unless you made D93k: give its
exact `-o region=` strings); what you did not do or could not verify. Say "not run" rather than guess.
