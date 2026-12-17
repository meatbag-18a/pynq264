# Brief: HDMI OUT clocking on BUFIO / BUFR (sub-agent, 2026-12-16)

You are a sub-agent of the orchestrator ("main") of the fpga-video-mirror project
(`/home/user/projects/fpga-video-mirror`): HDMI 1080p60 passthrough + H.264 capture on a PYNQ-Z1 (XC7Z020-1),
open toolchain only (yosys → nextpnr-xilinx fork → Project X-Ray), no Vivado, no Xilinx IP, no Linux on the
board. Read `CLAUDE.md` in full, then `docs/prompts/agent-tx-link.md` (the common part: the TV drop-out problem,
rules, VM/worktree setup; tasks A–C there are done), then `docs/phases/data/tx-B.md` and `docs/phases/data/tx-C.md`
in full (both merged into master: 48ac034, d3389ba). Read other files only as the work requires.

## Why

- The TV on HDMI OUT drops out only with mode A images (busy, ~65 % full die), never with the passthrough-only
  images (user). The recorded capture is clean, so the input side is healthy; the problem is the output side.
- **DS187 v1.21, -1 speed grade** (agent C, from the public datasheet): FMAX_BUFG = **464 MHz**, FMAX_BUFIO = 600
  MHz, FMAX_BUFR = 315 MHz; OSERDES DDR transmitter rated 950 Mb/s. Our x5 serial clock runs at **742.5 MHz on a
  BUFG** at 1080p60 (60 % over its rating), in both the old structure (RX MMCM → BUFG) and agent B's (bank-35
  PLLE2_ADV_X1Y2 → BUFGs `tx5` / `tx1`, `rtl/hdmi/hdmi_tx_clk.v`). An over-driven global tree loses duty-cycle and
  jitter margin, the more so on a busy die. The user wants to try Xilinx's normal OSERDES clocking instead:
  **x5 on BUFIO, x1 on BUFR** (BUFR is 148.5 MHz, well inside 315; BUFIO is 742.5, still over 600 but on the short,
  dedicated I/O clock path made for this). 1080p60 from a -1 part stays out of spec either way; the goal is the
  most margin the silicon allows.

## The task

1. **Feasibility, first and briefly** (report before building if any answer is no):
   - Can a PLLE2_ADV (or the MMCM) output in bank 35's clock region drive a BUFIO and a BUFR there? (7-series:
     the high-performance clock paths from the CMT to BUFIO/BUFR in the same region; UG472, the public
     7-series clocking guide, is the reference; check the PLL vs MMCM difference.) For OSERDES CLK/CLKDIV phase
     alignment, the usual scheme is one source clock into BUFIO (x5) and BUFR with BUFR_DIVIDE = 5 (x1).
   - Are all four HDMI OUT OSERDES (pins L16/L17, K17/K18, K19/J19, J18/H18, bank 35) in **one clock region**
     (BUFIO reaches only its own bank/region)?
   - **Toolchain:** does Project X-Ray document BUFIO/BUFR (`BUFIO`, `BUFR` sites, their FASM features incl.
     BUFR_DIVIDE) and does our nextpnr fork (pinned 4ed0f189; `pynq/src/nextpnr/himbaechel/uarch/xilinx/`: the
     fork already has regional-buffer placement code, see `xilinx.cc` and the `-o` options mentioning
     BUFHCE/BUFR/BUFIO) pack, place and route them, and emit the FASM? Build a tiny test design first (one
     OSERDES pair on BUFIO/BUFR) on the VM and check its FASM against prjxray's database.
2. **Design** on top of master (B's `TX_CLEAN` structure): a new `hdmi_rx_board` parameter, e.g. `TX_BUFIO = 1`
   (default 0 = today), that clocks the OSERDESes from BUFIO (CLK) + BUFR (CLKDIV), and the tx1-domain logic in
   front of them (tx_cdc's read side, C's OREG stage, the TX reset synchroniser) from the same BUFR. Everything on
   the BUFR must sit in that clock region: give main the exact region option(s) (prefixes + rectangle) for plan
   D93h. Keep the output symbol-exact with fixed latency; keep reset/lock sequencing safe (BUFR needs CLR/CE
   handling after the PLL relocks: document it). Thin wrappers for primitives under `rtl/hdmi/xil/`.
3. **Verify:** the HDMI benches touched (`sim/hdmi/run.py oserdes repeater tx_cdc tx_clock_ctrl ...`) plus a broken
   variant; a passthrough-only build on the VM (`rtl/hdmi/build.sh hdmi_passthrough_top`, with `TX_CLEAN = 1`,
   `TX_BUFIO = 1`) that places and routes with all clocks passing, and the FASM showing BUFIO/BUFR used; then a
   **mode A netlist**: commit in your worktree, synthesise from it
   (`flock /home/user/projects/fpga-video-mirror/build/todo_heavy.lock env TOP=mode_a_top
   OUT=/home/user/projects/fpga-video-mirror/build/areafix/cp35_dsp STAGE=synth REV=4ad7a68 DIAG=2
   CORE_DEFS='-DSAD_DSP -DPACC_DSP' TMPDIR=$PWD/build/tmp rtl/top/area.sh`; read area.sh's header first;
   then `cat constraints/pynq_z1_hdmi.xdc rtl/top/pynq_z1_mode_a.xdc > .../cp35_dsp/top.xdc`), and say what
   `mode_a_top` needs (it should set `TX_BUFIO = 1`).
4. Put the passthrough image under `/home/user/projects/fpga-video-mirror/build/bit/tx-D-bufio/` with sha256 and a
   README (useful as a functional check on the TV; it can't show the mode A effect).

## Rules

- Everything in `agent-tx-link.md`'s common part applies: the passthrough is a symbol-exact repeater independent
  of the capture; small area next to the I/O; no wires into the core regions; worktree setup (`source
  /home/user/projects/fpga-video-mirror/pynq/env.sh`, symlink the chipdb); the shared heavy lock by absolute
  path; **never hold the lock more than ~20–30 min** (a route that doesn't converge: stop it and rethink); one
  heavy job at a time; scratch under your worktree's build/.
- If the fork needs a change to support BUFIO/BUFR, describe it precisely first and report; fork changes go
  through main (the submodule is in the main checkout; your worktree doesn't have it).
- Commit by explicit path on your worktree branch, ending `Co-Authored-By: Claude Opus 5.5
  <noreply@anthropic.com>`; never push; never touch master. Results in `docs/phases/data/tx-D.md` on your branch.

## Report (your final message, for main)

Feasibility answers with sources; what you changed (branch, commits, files); the test design's and the passthrough
build's FASM evidence of BUFIO/BUFR; routed timing (tx1/BUFR clock, clk_px, clk_sys, others); area; benches and
broken variants run; the mode A netlist path and the exact region options for main's next package; risks; what
you couldn't verify. Don't claim anything you didn't run.
