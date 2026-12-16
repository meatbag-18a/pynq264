# Brief: CAVLC at 4 levels per clock + merged header words (sub-agent, 2026-12-16)

You are a sub-agent of the orchestrator ("main") of the fpga-video-mirror project
(`/home/user/projects/fpga-video-mirror`): HDMI 1080p60 passthrough plus H.264 capture on a PYNQ-Z1 (XC7Z020),
open toolchain only (yosys → nextpnr-xilinx fork → Project X-Ray), no Linux on the board. Read `CLAUDE.md` in
full (hard rules, ~70 lines); for everything else, read only the line ranges named here unless a finding needs more.

## Goal

Cut the H.264 core's cycles per macroblock on **large I frames** from ~160–180 to the pipeline floor (~120–135),
so that 1080p60 can encode every frame within 1/60 s at today's clock (~72–80 MHz) instead of needing ~88–91
MHz. **Quality must not change**: the bitstream must stay byte-identical (same syntax, same decisions); only
cycle counts may move. This is the core's S3 (entropy coding) side: `rtl/h264/h264_cavlc.v` (877 lines, instance
`u_cavlc`), `h264_mbwriter.v` (505, `u_mbw`), `h264_packer.v` (320, `u_pk`), `h264_pack_arb.v` (`u_arb`),
`h264_coef_feed.v` (`u_feed`), `h264_slicehdr.v` (`u_sh`), instantiated in `h264_core.v` lines ~520–560.

## What is known (a feasibility study, 2026-12-16: estimates, nothing built)

- Where I-frame cycles go (sources: the header of `h264_cavlc.v`; `docs/h264-core.md` §3.4–3.5;
  `docs/phases/06b-results.md` "R1b"): the bit path is limited by **words, not bits** (~5 bits per CAVLC word
  at low QP). A token carries K = 2 levels; since R1b, coeff_token and run_before ride in the first and last
  tokens. Measured 160 cycles/MB at 1,750 bits/MB (noisy content; model 164); PLAN's ~180 is the worst I
  frame. Floors: coefficient load 1 row (4 coefficients) per clock → 4 clocks/block, 26 coded blocks → ~104
  cycles/MB; the packer takes 1 word (≤ 32 bits) per clock; ~8 header words per I4x4 MB (mb_type, 4 mode words,
  chroma pred, cbp, qp_delta) are serialised with the CAVLC tokens through the packer arbiter. A dense block
  (12–14 levels) needs 6–7 K=2 tokens, more than its 4-clock load: that is the excess over ~135.
- **(a) K = 4 levels per token** (estimate: 160 → ~120–130 cycles/MB, +400–700 LUT; going K = 1 → 2 cost ~300
  LUT, decision D11). Keep the S2 → S3 feed width unchanged.
- **The trick for (a)** (the user likes clever arithmetic like this; tables and bit tricks are welcome): each
  level's suffixLength update is a map from {0..6} to {0..6}. Compose the four levels' maps one pipeline stage
  early (f21, f321, f4321, as carry-lookahead does), so the per-clock loop is one 7:1 mux of 3 bits, shallower
  than today's two chained `sl_upd` (`h264_cavlc.v:480–505`). Verify any table/composition exhaustively.
- **(b) merged header words** (estimate: −~5 cycles/MB, +150–250 LUT in `u_mbw`): write mb_type + pred modes +
  cbp + qp_delta as fewer, longer packer words where they fit in 32 bits.
- **Only if K = 4 tokens often exceed 32 bits:** a 64-bit packer input (its alignment shift could use 2–4 spare
  DSP48E1s: DSP columns x 147 and x 158 run through S3's corner, ~20 free sites each). Measure the spill rate
  first and report it; don't build this unless needed.
- Rejected: a second CAVLC engine (too big), PS offload (the ARM must never touch pixel data).

## Constraints (the user's and the project's)

- **Bit-exact**: NAL bytes and reconstruction identical to today on every regression case; cycle counts may
  only go down (report any case that goes up).
- **Area and placement**: S3's floorplan regions (plan D93f in `rtl/h264/eval/floorplan/plans.py`, don't edit
  it): `u_cavlc`/`u_feed`/`u_sh` at x 151–186, y 96–156 (~58–60 % LUT-full after placement on cp31), `u_mbw`/
  `u_pk`/`u_arb` at x 119–150, y 104–156 (~64–67 %). Keep regions ≤ ~70 %: budget roughly **+700 LUT in
  u_cavlc and +250 in u_mbw/u_pk**; say if you need more. **u_cavlc must not overlap u_mbw** (user). Don't add
  wires between S3 and other blocks (the S2 → S3 feed stays as is). S3's corner has never been congested.
- **Timing never deepens logic**: per endpoint, `rtl/h264/eval/fanout/wsta.py
  pynq/opt/share/yosys/xilinx/cells_sim.v <netlist.json> [N] [regex]` (cells' specify delays, no routing;
  `DUMP=file` writes all endpoints). Synthesise the block alone with `rtl/top/blk_syn.sh` (read its header) or
  the whole top at the end; compare `h264_cavlc` / `u_mbw` / `u_pk` endpoints against the current master. abc9
  remaps unchanged logic by ±2 levels / a few hundred ps between runs: judge per endpoint, control synth if unsure.
- **Must not be undone** in these files: `h264_cavlc`'s analysis stage (39a3716) and the **V-stage two-entry
  skid** (7b55444: the ready seen by U/W/T/C is `!x_valid`, a register; removing it brings back a 9-level ready
  chain, cp18's worst clk_core path); `h264_mbwriter` topmem read in S_REC into the BRAM latch and copied to
  `t_ctx` in S_CTX (5d4392e: don't read it in S_CTX); the nC average without a carry chain (d2a1c6b);
  `h264_coefbuf` registered `mi_ready` and two copies of `ir` (398d27e). yosys `opt_merge` merges identical
  flip-flops (`keep` doesn't stop it): duplicates must be FDRE primitives under `SYNTHESIS` or registers with a
  different D producing the same sequence.

## Gates (run them; report numbers)

- Benches: `source pynq/env.sh; sim/h264/run.py <bench>` for the CAVLC / S3 benches (`cavlc`, `s3`, `core` and
  their `BUG` variants: see sim/h264/run.py), plus a new broken variant for new logic where cheap.
- Core regression: `sim/hardh264/regress.py --quick --profile new --ab <reference model>`: **54/54**, NAL bytes
  and reconstruction identical. Build the reference model from the current master first (as the cp32 agent did:
  a model from master's rtl/h264 vs yours). Cycle counts will differ (that is the point): report per-case cycle
  deltas and confirm none goes up; if `--ab` insists on equal cycles, report how you compared.
- **I-frame cycles**: measure cycles/MB on large I frames before and after, e.g. `--idr-interval 1` at low QP
  (0–20) on 1080p clips (`--clips`, `--qp`, `--only`; read regress.py's `SOURCES` and `PROFILES`). Report the
  worst-frame and average cycles/MB, bits/MB, and the implied 1080p60 per-frame clock (cycles/MB × 489,600 / s).
- Area: LUT/FF/DSP/BRAM per block before → after; wsta per-endpoint for the changed blocks.

## VM, git, scope

- 2 vCPUs, ~5.8 GB, OOM-crashed twice: **one heavy process at a time** (yosys, Verilator builds, the
  regression, slow benches) under `flock build/todo_heavy.lock`, `nice -n 19`, MemAvailable ≥ 1.5 GB (2 GB for
  synthesis). **No nextpnr** (placement/routing is done on the user's host). `/tmp` is a 1 GB tmpfs: scratch under
  `build/` (`TMPDIR`). Shell `sleep` returns early (`timeout N tail -f /dev/null`). `rm -rf "${VAR:?}"/...`.
- Commit by explicit path on master, small checkpoint commits (limits can stop you without warning), messages
  ending `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never push; never rename/delete branches.
- You may edit: `rtl/h264/h264_cavlc.v`, `h264_mbwriter.v`, `h264_packer.v`, `h264_pack_arb.v`,
  `h264_coef_feed.v`, the matching benches under `sim/h264/` (and models there), and the cycle model if there is
  one for S3. Don't edit other rtl/ files, `rtl/h264/eval/floorplan/*`, `rtl/top/`, docs other than your own
  results file, `PLAN.md`, `CLAUDE.md`, `vendor/`, `pynq/`, `build/handoff/`. Results go in
  `docs/phases/data/cavlc-k4.md` (new), committed.
- Do (a) first, then (b). If (a) turns out much costlier than estimated (area > budget, or a deeper loop you
  can't avoid), stop and report with numbers rather than pushing on.

## Report (your final message, for main)

What you changed (commits, files, line ranges); the I-frame cycles/MB before → after (worst and average, with
bits/MB and the implied 1080p60 per-frame clock); the regression result (54/54, bytes/recon identical, cycle
deltas); the K = 4 token spill rate past 32 bits; LUT/FF/DSP/BRAM per block before → after; per-endpoint wsta for
the changed blocks; the broken variants run; what you did not do or could not verify. Say "not run" rather than
guess; don't claim anything you didn't run.
