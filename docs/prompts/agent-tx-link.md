# Brief: HDMI OUT → TV dropouts, three fixes in parallel (sub-agents, 2026-12-16)

You are one of three sub-agents of the orchestrator ("main") of the fpga-video-mirror project: HDMI 1080p60
passthrough plus H.264 capture on a PYNQ-Z1 (XC7Z020-1), open toolchain only (yosys → nextpnr-xilinx fork →
Project X-Ray), no Linux on the board. Read `CLAUDE.md` in full (hard rules, ~70 lines). Read this file's
common part and **your own task section** (A, B or C, named in your prompt); read the other sections only to
avoid overlapping. Read other files only at the line ranges named here unless a finding needs more.

## The problem and what is established

- The TV on HDMI OUT shows occasional dropouts (black for ~1 s, then back), idle or recording alike (user).
- A mode A recording made at the same time has **no** dropouts, and the HDMI RX status during it stayed clean
  (`HDMI_ST 0x01041F5F`: lanes and deskew locked, `err_sticky` 0, no capture gaps; `build/results-bt36/`).
  The capture taps the passthrough after RX decode (`rtl/hdmi/top/hdmi_rx_board.v` ~300–330: deskew →
  `hdmi_repeater` register → `hdmi_tx_phy` OSERDES), so the input side is healthy; the fault is after the tap:
  the TX path, the cable, or the TV's receiver. `sink_hpd=0` in the status is normal (the TV's HPD pin is
  active-low; HPD events would also interrupt the source and show in the recording).
- **Working assumption (user, 2026-12-16): TX → TV link margin** (survey cause M10,
  `docs/phases/03-dropout-survey.md` lines ~263–300; also §8 "Implementation" ~901–1090 for the F1–F3 fixes,
  the diagnostic counters and the passthrough builds). Key facts there: the board drives 1.485 Gb/s per lane
  from OSERDESE2 into TMDS_33 OBUFDS in HR bank 35 (HDMI OUT pins L16/L17 clock, K17/K18, K19/J19, J18/H18; IN
  is bank 34); TMDS_33 has no drive / slew / pre-emphasis knobs; the TX clocks (x5 serial, x1 pixel) are the
  **RX MMCM's outputs** (`hdmi_rx_phy.v` 1–58: IBUFDS → MMCM → BUFGs; `xil_mmcm.v:30`
  `BANDWIDTH("OPTIMIZED")`), so the source's jitter passes to the TV shaped by that MMCM. The same x5/x1 clocks
  also sample the input (ISERDESE2), so changing that MMCM changes RX tracking too.
- The RX MMCM is reprogrammed over DRP per input clock class (`rx_clock_ctrl.v`, `mmcm_drp.v`, tables from
  `rtl/hdmi/gen_tables.py` → `mmcm_drp.vh`; filter/lock values `gen_tables.py:124–163`, today
  `filter_lookup_optimized` only); `sim/hdmi/check_mmcm_drp.py` checks the tables against a FASM.
- The TX keeps running through RX events (F2/F3: `txsplit`, qualified lock), resets synchronous to CLKDIV.
- The user is trying another cable meanwhile. Physical options are theirs; yours are in the FPGA.

## Rules (the user's and the project's)

- **Passthrough must never depend on the capture path; it is a symbol-level repeater** (CLAUDE.md). Every TMDS
  symbol out equals the symbol in (fixed latency is fine). Mode A's capture taps it; don't change the tap.
- `rx_lane_align` and everything before the repeater are out of scope; if you must touch the RX path, the
  lane-align equivalence bench (`sim/hdmi/lane_align_eq.sh`, seeds 1–8) is mandatory.
- **Floorplan / area**: the HDMI logic lives in the capture rectangle (`b.` and `fe.`, x 119–183, y 0–95 in
  plan D93f, ~56–63 % LUT-full; its routing has never been the problem). Keep additions small (tens to a few
  hundred LUT/FF) and next to the I/O; no new wires into the core (H.264 encoder) regions, which are the
  congested part of the die. Clocking resources: the xc7z020 has 4 MMCM + 4 PLL; mode A uses PLLE2_ADV 0/4
  (cp31 utilisation). A BUFG / regional clock must sit in the clock region of what it drives (bank 35's CMT
  for HDMI OUT; bank 34's for HDMI IN).
- No new hardware, no Vivado, no Xilinx IP (primitives directly, in thin wrappers under `rtl/hdmi/xil/`).
  Clever, cheap solutions are welcome (the user likes them); nothing that deepens a critical path.
- **Verification**: cocotb benches `source /home/user/projects/fpga-video-mirror/pynq/env.sh; sim/hdmi/run.py
  <bench>` (`oserdes`, `repeater`, `rx_clock_ctrl`, `rx_rst_ctrl`, `rx_chain`, `hdmi_diag`, … — see
  `sim/hdmi/run.py`), plus a broken variant for new logic where cheap. A **passthrough-only bitstream** can be
  placed and routed on the VM: `rtl/hdmi/build.sh hdmi_passthrough_top` (read its header; `SEED=`, `OUT=`;
  `NEXTPNR_HIMBAECHEL_BIN=` picks the original openXC7 nextpnr `nextpnr-himbaechel.orig` vs the fork; ~10–20
  min). That is the image the user tests on the TV (power-cycle the board before loading a PL-only image over a
  mode A one). Mode A (`mode_a_top`) can only be placed and routed on the user's host: describe what it needs;
  main packages it.
- **Report timing** for every image you build: `tclk_g` (TX byte clock: today 457–565 MHz vs 148.5),
  `clk_px` (RX pixel), `clk_sys`, and any new clock. Check the routed log's critical paths for your change.

## VM, git, worktree

- You run in **your own git worktree** (a branch of master): commit there by explicit path, small checkpoint
  commits, messages ending `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never push, never rename
  or delete branches, never touch master or the main checkout's files. Main merges your branch.
- Your worktree's `build/` is empty and the toolchain lives in the main checkout: use
  `source /home/user/projects/fpga-video-mirror/pynq/env.sh` and
  `ln -s /home/user/projects/fpga-video-mirror/build/chipdb build/chipdb` (read-only use). Submodules
  (`vendor/hardh264`, `pynq/src/*`) are not checked out in the worktree; you shouldn't need them.
- The VM (2 vCPUs, ~5.8 GB) has OOM-crashed twice: **one heavy process at a time** (yosys, nextpnr, Verilator,
  slow benches) under `flock /home/user/projects/fpga-video-mirror/build/todo_heavy.lock` (that absolute
  path: the lock is shared with the other agents and main), `nice -n 19`, MemAvailable ≥ 1.5 GB (2 GB for
  nextpnr). Two other agents of this group and a CAVLC agent share the lock: keep heavy jobs short, never hold
  the lock while thinking. `/tmp` is a 1 GB tmpfs: scratch under your worktree's `build/`. Shell `sleep` returns
  early (`timeout N tail -f /dev/null`). `rm -rf "${VAR:?}"/...` (a hook blocks the bare form).
- Put each bitstream you want the user to try under
  `/home/user/projects/fpga-video-mirror/build/bit/tx-<task letter>-<short name>/` with its sha256 and a
  one-line README (what it is, which nextpnr, seed). Results doc: `docs/phases/data/tx-<task letter>.md` in
  your branch.

## Task A: RX/TX MMCM bandwidth (survey option T4)

Add a compile-time `MMCM_BW` parameter ("OPTIMIZED" default = today, "LOW", "HIGH") from the top
(`hdmi_passthrough_top`, `hdmi_rx_board`, `mode_a_top` via `hdmi_rx_board`'s parameter) down to `xil_mmcm`'s
`BANDWIDTH`, with the matching per-class FILTER and LOCK DRP values in `gen_tables.py` (the 7-series MMCM
filter/lock tables per bandwidth are public in Xilinx's XAPP888 reference code and in open-source MMCM DRP
code; cite your source in the doc, and check `mmcm_drp.vh` against a FASM with `check_mmcm_drp.py` for each
setting). LOW passes less source jitter to the TV but tracks the input less tightly (RX eye); HIGH the reverse.
Build passthrough-only images for LOW (first) and HIGH, report their timing, and say what the user should
look for (TV dropouts, and RX health: `err_sticky`, lane locks via `hdmi_st` / the diag image's counters). If
the passthrough-only top has the diagnostic counters (`DIAG`), keep them on in these test images.

## Task B: a jitter-cleaning clock stage for TX only

Generate the TX clocks (x5 serial, x1 parallel) from a second clock stage (a free PLLE2_ADV or MMCM, LOW
bandwidth, in bank 35's clock region) driven by the RX clock, so the TV sees a filtered clock while the RX
keeps today's tracking. The repeater's data (rx1 domain) then crosses into the TX domain: same frequency,
locked, unknown fixed phase: design that crossing properly (e.g. a small elastic FIFO with gray pointers and a
centred start, or a provably safe phase-aligned transfer), keep the output symbol-exact with fixed latency
after start-up, and define reset/lock sequencing (the second stage loses lock when the RX MMCM is reset or
reprogrammed: keep F2/F3's intent, TX clean-up without glitches). Check the clock-region placement in the
routed result and that no BUFG/BUFR rule is broken. Build a passthrough-only image, report timing including the
crossing, and list what the user should watch. Coordinate with task A only through main (both touch clocking:
keep your changes to new modules plus the minimum hookup in `hdmi_rx_board.v` / `hdmi_tx_phy.v`).

## Task C: the last hop before the output serialisers

Find out whether the fork times the path from the repeater register (`hdmi_repeater`, rx1) to the OSERDESE2 D
inputs (CLKDIV = rx1) and the OSERDES CLK/CLKDIV relationship at all: does the chipdb have OSERDESE2 setup/hold
arcs (remember: before cp24 the chipdb had no DSP48E1 arcs at all, so every DSP path was untimed: check the
same kind of gap here, `vendor/nextpnr.md` and `docs/pnr-tips.md` §3 explain how DSP timing was added)? What is
the routed delay of that hop in a passthrough-only build and (from its log, `build/results-cp31/out/E7/pnr.log`)
in cp31 E7? If it is untimed or long/variable, fix it: e.g. place the 30 repeater output flip-flops next to the
OLOGIC sites (an extra register stage in `hdmi_tx_phy` / `xil_oserdes10` with placement constraints the fork
supports, or a small `-o region=` for those cells: say the exact option), or add the missing timing arcs if the
fix belongs in the fork (then describe it; fork changes go through main). Build a passthrough-only image with
the fix, report the hop's delay before/after and the clocks.

## Report (your final message, for main)

What you found and changed (branch name, commits, files, line ranges); the bitstreams for the user (path,
sha256, what to look for on the TV); routed timing per image (tclk_g, clk_px, clk_sys, new clocks, the critical
paths of your change); area (LUT/FF/clock resources); the benches and broken variants you ran with results;
what mode A needs (parameters, region options) for main's next host package; risks (RX tracking, congestion,
clock placement); what you could not verify. Say "not run" rather than guess; don't claim anything you didn't run.
