# Session prompt: placement, routing and timing closure of the mode A design

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`), board PYNQ-Z1 (XC7Z020-1CLG400C). Your job
is to get the **combined mode A design** (HDMI passthrough + capture + the
H.264 core, 1080p60 clock target) placed, routed and meeting timing with the
open toolchain, **without removing or changing any function**, and to
deliver a bitstream.

Written 2026-12-12, after closure-plan steps 1 to 4 and package CP14. Read
`CLAUDE.md` and `docs/prompts/orchestrate-phase-7.md` first: the user
preferences, machine rules and subagent rules there all apply. This file
adds what was learned since and the plan from here.

**You can start now, on the dev VM alone.** The user's faster host is not
available for now, and its runs take hours. Phase A below needs neither the
host nor any result that is still on it. Phase B is the host work; it starts
only when the user says the host is free, and **step A1 must be done before
any further host run** (user's rule).

## Status, 2026-12-12 night: read this first

- **`cp12dr` is back: the core alone routes.** The K65 placement routed to 0
  overused wires with both routers: 70.01 MHz (box budget) and 69.16 MHz (default),
  16 % below its post-placement 83.27 MHz and 2.3 % below the 71.67 MHz target, on
  Run 4's netlist (no run-5 fixes, carry cuts or A4). Details: 07-results, "cp12dr".
- **Out on the host: `cp15a` and `cp15b`** (`make_cp15.sh`): the combined design
  after A4, without (`build/mode_a_fe0`) and with the front-end stand-in
  (`build/mode_a_fe1`). Each places twice (beta 0.5 with `-o lut-density=0.65`, and
  beta 0.5 alone) and routes the placements with the box-budget and default routers.
  No capture region and the stock HeAP stop rule: both wait for the fork work.
  One file comes back per package: `results-cp15a.tgz`, `results-cp15b.tgz`.
- **Rule of thumb from cp12dr:** a routed clock is ~16 % below the post-placement
  estimate, so `clk_core` needs ≥ ~86 MHz after placement.
- **The real design is being built** (`rtl/fe/`, `rtl/enc/`, `rtl/top/mode_a_top.v`;
  docs/frontend-interface.md); the package after `cp15` uses it instead of the
  stand-in. Motion-search additions (odd MVs, coarse search, a row-order change
  in `p_refwin` that saves LUTs) are on branches `todo/*`, to be merged once
  cycle-neutral and verified.
- Still in work in the fork: `-o heap-patience=N` and the region legalisation.

The afternoon status below stays valid where this section says nothing else.

## Status, 2026-12-12 afternoon

`cp12d` and `cp14d` are back (07-results, sections "cp12d" and "cp14d"). This
section wins over the midday status below and over the plan.

- **Core alone, `cp12d`:** K65 (`-o lut-density=0.65`) 83.27 MHz and K50 (no target)
  79.59 MHz after placement; K72 and K78 66.94 and 63.36 MHz. The difference is
  HeAP's stop rule (5 iterations without a better legal placement): the slow two
  ended at iteration 10, the fast two ran 28–29. The density option does not lower
  the per-bin density (as many bins above 90 % with it as without).
- **Combined, `cp14d`:** every job with `-o region` failed in HeAP iteration 1 (a
  region-constrained capture carry chain finds no legal place next to the core's
  chains). No combined placement exists with the new options.
- **Out on the host:** `cp12dr`: K65 and K50 routed with the box-budget router,
  K65 also with the default router (reload flow). One file comes back:
  `results-cp12dr.tgz`, into `build/handoff/cp12dr_results/`.
- **In work on the VM (fork):** a settable HeAP stall limit (`-o heap-patience=N`,
  default 5), and the region legalisation fix with a fast, informative failure.

**Next steps, in order:**
1. Read `cp12dr`: does a good core placement route with the box-budget router, and
   at what Fmax. A floor near 3k again means local density still blocks routing
   (then B2, more area, or the density option after all).
2. When the fork changes pass their VM checks: build `cp15` from `build/mode_a_fe0`
   and `build/mode_a_fe1` with a higher patience (10–12); placements with the
   capture region and without (control), density 0.65 and none; the box-budget
   router as the main one, the default router as the baseline.
3. Phase B as below.

`collect.sh` now writes one file, `results-<tag>.tgz`, which includes the
placements made on the host and the `top.fasm` of every routed job.

## Status, 2026-12-12 midday (superseded where the section above differs)

Phase A is done except the `cp15` package. The host has been available since
the morning; long runs go there as hand-off packages (user). Numbers and
details are in `docs/phases/07-results.md` (sections V3, A1, A2/A3, A4, A5,
A6, cp14r). Where this section and the plan below differ, this section wins.

| step | state |
|---|---|
| B0 | V3 read: it was stopped by the old stall rule at iteration 1; placement figures only |
| A1 | **done and verified on the host**: fork 878a25e + 68242b5; reload matches the full flow (72,066 / 72,014 core, 86,367 / 86,849 combined). `reload` is the runner's default |
| A2 | **done**, fork 0a56d91: `-o region=<prefix>:x0,y0,x1,y1`, `:none`, longest prefix wins. Capture region `b.:128,0,183,103` (the HDMI I/O is at x = 185, on the right edge). Verified on the capture design alone; the combined check is `cp14d` |
| A3 | **committed, not verified**, fork 95024cd: `-o lut-density=F`. It is a spreader target, an average, not a per-bin limit (capture alone at 0.70: mean 67 %, 16 of 68 bins still above 80 %). Core and combined checks are `cp12d` and `cp14d` |
| A4 | **done** except the CAVLC V→S stage (skipped: it would change cycle counts). 54-case regression identical. Not yet placed or routed |
| A5 | **done**: stand-in `rtl/top/fe_standin.v` (`FE_STANDIN=1`), status words on GP0 (`STATUS_GP0=1`, read with `mirrorctl status` or `jtag/bringup.sh hdmist`). Not tried on the board |
| A6 | resynthesised: `build/mode_a_fe0/` (70.3 % pack upper bound) and `build/mode_a_fe1/` with the stand-in (75.8 %). **`cp15` not built**: it waits for the host results below |

**On the host / to come back** (packages in `build/handoff/`):
- `cp12d`: core alone, placement only: K50 (baseline), K72, K65, K78.
- `cp14d`: combined CP14 netlist, placement only: D75, D70, D65 (density + region),
  C70 (density only), D70X (region with `b.aud.cap.` exempt).
- Bring back `results-<tag>.tgz` and `placements-<tag>.tgz`.

**Already back:** `cp14r` (`build/handoff/cp14r_results/`): on the CP14 placement the
box-budget router (`--router2-cong-mult 0.5 --router2-bb-budget`) fell to 3,251
overused wires at iteration 19 and was flattening; the default router's floor is
13,528 and the bounded-box router's 8,633. The nets with the most overuse are the
ones A4 has since fixed.

**Next steps, in order:**
1. Read `cp12d` and `cp14d`: post-placement clocks against the gates (`clk_px` ≥ 155,
   `clk_sys` ≥ 130, `clk_core` ≥ ~82 MHz), the density maps, HeAP time. Choose the
   density setting and whether `b.aud.cap.` is exempt. If bins still sit above 90 %,
   the density option needs a carry-chain target or a legaliser check first (fork).
2. Build `cp15` (A6) from `build/mode_a_fe0` **and** `build/mode_a_fe1`, with the
   chosen region and density. Router variants: the box-budget router as the main
   one, the default router as the baseline, one `-o carry-di-bypass=fit` placement;
   the bounded-box variant is dropped. The returned `cp14d` placements can also be
   routed directly with the reload flow (old netlist) if a router answer is wanted
   before `cp15`.
3. Phase B as below.

**User's answers on A5 (2026-12-12):** HP port assignment is undecided and stays with
the Phase 7 PL task; budget the colour converter conservatively (1080 → 1088 padding
and YCbCr 4:2:2 input included); PLAN.md §9 carries the A5 estimate until there is a
measurement.

**VM state:** memory is the limit (5.8 GB, swap full, 1.1–1.8 GB available with the
other sessions open). Whole-design synthesis fits (1.5 GB, ~5 min). Placements of the
core or the combined design do not belong on the VM any more. Test binaries must be
named `nextpnr-himbaechel`, or `pgrep -x nextpnr-himbaec` misses them.

## Done when

All of these hold for one bitstream of the combined design:
- router2 finishes with 0 overused wires;
- routed timing passes on every clock:

  | clock | target |
  |---|---|
  | `clk_core` (H.264 core) | ≥ 71.67 MHz, the 1080p60 group-average clock + 10 % |
  | `clk_px` (pixel clock: tap, audio, capture) | ≥ 148.5 MHz |
  | `clk_sys` | ≥ 125 MHz |
  | `clk_rd`, FCLK0, JTAG | ≥ 100 MHz |
  | `tclk_g` (TMDS byte clock) | ≥ 148.5 MHz |

- the passthrough is bit-exact on the board with that bitstream (user's
  check), and loading it leaves the passthrough working;
- no function was removed: same core output (54-case regression identical),
  same capture/audio behaviour, 1080p60 target unchanged.

The user decides anything that changes function, PLAN.md decisions or
hardware. Fallbacks of that kind are listed at the end; don't take them.

## Where things stand (measured)

Details: `docs/phases/06b-results.md` (Run 4, cp12, cp12f, timing fixes),
`docs/phases/07-results.md` (area, carry chains, CP14),
`docs/phases/07-capture-area.md`.

- **The design:** `rtl/top/mode_a_draft_top.v`. It holds `hdmi_rx_board`
  with `DEBUG=0` (instance `b`) and the core on an LFSR harness (instance
  `h`), on the merged MMCM's 71.67 MHz clock. It is a fit-and-timing
  vehicle: the colour converter, MB writer, feeder, AXI masters and NAL
  writer of Phase 7 are not in it yet (see "Budget for the front end").
  The synthesised netlist is `build/mode_a_cp14/top.json` (+ `top.xdc`).
- **Area after the cuts:**
  - pack-only upper bound: 37,525 LUT positions, 70.5 %, with
    `-o carry-trim=on`. It was 87.8 %, where HeAP never finished an
    iteration.
  - placed: **61.6 %** (32,752 positions at beta 0.45; 32,669 at 0.5).
  - 58 RAMB36 + 3 RAMB18, 25 DSP of 220, 2 MMCM.
- **Placement completes**, but slowly: HeAP + SA took 65 min on the user's
  host (beta 0.5, two jobs in parallel) and 2 h 22 min on the VM
  (beta 0.45).
- **Post-placement timing** (CP14; `--freq 100`, fork binary, carry-trim):

  | variant | beta | `clk_core` | `clk_px` | `clk_sys` |
  |---|---|---:|---:|---:|
  | V1 (host) | 0.5 | 85.77 MHz (pass) | **144.45 (fail)** | **80.75 (fail)** |
  | V5 (VM) = P (host) | 0.45 | 72.93 (pass) | **131.04 (fail)** | **112.94 (fail)** |

  - Both capture clocks fail in both placements.
  - The core loses 15 % when the placement is spread from 0.5 to 0.45.
  - V5 and P are the same placement from two machines: the flow is
    deterministic across hosts.
- **Why the capture clocks fail:** distance, not logic depth.
  - At beta 0.45 the 200 worst `clk_px` paths have a mean start-to-end
    distance of 159 tiles and a median detour of 1.08: straight but very
    long. 473 connections fail (mean length 75 tiles).
  - At beta 0.5 the worst clock is `clk_sys` (−4.46 ns): start-to-end 147
    tiles, 292 tiles of wire per path.
  - They start at the `hdmi_audio` tap pipeline registers
    (`hdmi_audio.v:96`), `hdmi_pkt_ecc`, `hdmi_pkt_parse`, and a register at
    `hdmi_rx_board.v:116`.
  - **In the placement** (P's `placed.json`), the capture cells (`b.`) fill
    a strip only ~4 bins (32 tiles) wide and ~100 tiles tall along the
    left edge of the logic area, next to the PS: grid x ≈ 48–79,
    y ≈ 0–108. Alone, the capture design made 158.8 and 129.0 MHz.
- **The placer leaves a whole block of the chip empty.** LUT-position
  occupancy per 8×8-tile bin of P's placement (beta 0.45):
  - grid x ≈ 48–111, y ≈ 0–103 (the main block): 90–100 % in nearly every
    bin;
  - grid y ≈ 104–143, all x (the bottom rows): 90–100 %;
  - **grid x ≈ 136–183, y ≈ 0–103 (the right-hand block): 0 %**, apart
    from its first bin column at ~80 % and a few stray cells.

  So ~61.6 % of the device is occupied at 90–100 % local density, and the
  rest is unused. `--placer-heap-beta` does not give a per-bin density
  target here: HeAP's spreader counts the 5LUT and the 6LUT bel of every
  position, so 0.45–0.5 allows 90–100 % of positions.
- **Routing still diverges with the default router** (CP14 V5).
  - Overused wires: 86,849 → 38,259 → 21,813 → 15,782 → 13,932 →
    **13,898 (iteration 6)**, then up to 24,164 at iteration 14.
  - At the floor, 39 % of overuse is on LUT input pins and 43 % on
    SINGLE/DOUBLE wires; long wires are under 6 %.
  - It is concentrated in the 8×8 bins at grid y ≈ 64–104.
  - Nets with the most overuse:
    - `u_x.u_ldc.hcol` / `hrow` (registers added in the run-5 timing fix);
    - `u_s1.u_sad.in_tag[5]`;
    - `u_win.l4_s[2:1]`;
    - `u_x.u_ldc.rnd`;
    - on the capture side, `aud.a.rst_dec` and `dec.ecc.done`.
- **Bounded router on the combined design: no data yet.** V1 (beta 0.5,
  `--router2-cong-mult 0.5 --router2-bb-expand-max 3`) reached iteration 1
  (97,908 overused wires, 1.41M wires) and was then killed by the old
  25-min stall rule, which is fixed in `run.sh` (21e1164). V3 ran on the
  host overnight; its files are not here yet. Don't wait for them.
- **Router settings on the core alone** (cp12f): `--router2-cong-mult 0.5
  --router2-bb-expand-max 3` lowered the floor 18 % but flattened. The
  clock target makes no difference while timing fails (criticality is
  relative to the worst slack).
- **Tool facts:**
  - **A reloaded placement routes badly.** With `--no-pack --no-place` the
    xilinx uarch never builds the measured delay matrix (built in
    `prePlace`), so iteration 1 has ~37 % more overuse. Every experiment
    so far therefore repeated placement.
  - **Fork-built passthrough image:** one fork (T2) build looked bad on the
    TV and one looked fine; input side clean both times. Low priority
    (PLAN.md "Later TODOs (quality)"), but the final bitstream needs the
    board check anyway.
  - **Passed on the board:** `-o carry-trim=on`, and the eye map in
    LUT-RAM.
  - nextpnr has no Python in this build. `-o pr-window` exists but is
    exclusive (partial reconfiguration): too strict for a floorplan.

### Data on the VM you can use without the host

| what | where |
|---|---|
| combined netlist + XDC (CP14) | `build/mode_a_cp14/top.json`, `top.xdc` |
| combined placement, beta 0.45 (= V5's) | `build/handoff/cp14_results/out/P/placed.json` (+ `place_metrics.txt`, `place_hops.txt`) |
| V1 log and place metrics (beta 0.5) | `build/handoff/cp14_results/out/V1/` |
| V5 log, heatmaps for iterations 1–14 | `build/cp14_vm/cp14/out/V5/` |
| core-alone placement (Run 4 netlist, beta 0.5) | `build/handoff/cp12f/cp12_out/P/placed.json` |
| core-alone full-flow router curves | `build/handoff/cp13/cp12f_results/cp12f_out/` |
| core netlists: Run 4, run 5, run 6 | `build/handoff/run4/inputs/top.json`, `build/h264/pnr_core_r5/`, `build/h264/pnr_core_r6/` |
| analysis tools | `rtl/h264/eval/congestion/` (`pnr_index.py`, `lut_density.py`, `heatmap.py`, `families.py`, `rudy.py`), `rtl/h264/eval/carry/`, `rtl/hdmi/tools/area/`, `rtl/top/area.sh` |

## What still blocks closure

1. **Experiments are slow**: each needs a full placement (over an hour on
   the host, over two on the VM) because a saved placement can't be
   reused.
2. **The placer packs to ~100 % locally and leaves the right-hand block
   empty**; the router then lacks LUT-pin and short-wire capacity.
3. **Capture logic is stretched into a tall strip**, so the capture clocks
   fail, and capture nets run through the core's area.
4. **Core timing margin shrinks when the placement spreads** (85.8 →
   72.9 MHz before routing); routing will cost several percent more.

## Plan

Each step has a gate. Stop and report if a gate fails in a way the
fallback under it does not cover.

### Phase A: on the VM, start now

VM rules: 2 vCPUs, ~5.8 GB. One nextpnr at a time; every wait loop tests
the process by exact name (`pgrep -x nextpnr-himbaec`): `pgrep -f` matches
the waiting shell itself. Heavy jobs at `nice -n 19`, `TMPDIR` under
`build/` (`/tmp` is a 1 GB tmpfs). A run over ~1 hour needs the user's OK
first; the two such runs this phase may need are marked.

Run A1, A2 + A3 (one fork agent after A1, or A2/A3 in sequence), and A4 as
parallel subagents: A1–A3 are fork work in different files of
`pynq/src/nextpnr`, A4 is `rtl/h264` and `rtl/hdmi`. Fork commits are one
per topic on `carry-di-bypass`, as meatbag-18a; rerun
`rtl/h264/eval/carry_test/run.sh`; bump the pin, `NEXTPNR_FORK_HASH` and
`vendor/nextpnr.md`.

#### A1: delay matrix on a reloaded placement (fork; mandatory before any host run)
- **Change:** build the delay matrix in `preRoute` when a pre-placed
  design was loaded (`dm_valid` false, `-o delay-matrix` not `off`).
  File: `himbaechel/uarch/xilinx/xilinx.cc`, next to the existing "loaded
  a pre-placed design" block.
- **Check 1 (core alone, ~20 min):** reload
  `build/handoff/cp12f/cp12_out/P/placed.json` with the `.orig`-equivalent
  options and stop after router iteration 1. It must show ~72,014
  overused wires (full flow), not 98,726 (old reload).
- **Check 2 (combined, ~30–40 min):** reload
  `build/handoff/cp14_results/out/P/placed.json` with `-o carry-trim=on`
  and stop after iteration 1. Target: V5's 86,849.
- A small difference is acceptable if explained (the matrix's sources are
  sampled). Record both figures.
- **Effect:** `FLOW=reload` in the hand-off runner
  (`rtl/h264/eval/handoff/run.sh`) becomes valid: one placement feeds any
  number of router variants. Make `reload` the default again in `run.sh`
  and the README once the checks pass.

#### A2: soft placement regions (fork + coordinates)
- **Change:** a placement-only region option, e.g.
  `-o region=<cell-name prefix>:x0,y0,x1,y1`, repeatable.
  - It reuses nextpnr's `Region` constraint, which HeAP and the legaliser
    already honour and `pr_window_constrain_cells()` already sets up.
  - It leaves out pr-window's exclusivity and routing rules: other cells
    may share the rectangle and any net may route through.
  - Cells are matched by name prefix after flattening: `b.` is
    `hdmi_rx_board`, `h.` the core. Most cells are anonymous
    (`$auto$...`, `$abc$...`); match those through the nets or the `src`
    attribute they carry, or add `(* keep_hierarchy *)`-free name hints in
    synthesis (e.g. yosys `rename -hide` off, or a `-o region-src=<file
    path prefix>` variant that matches the `src` attribute). Decide and
    document; an option that only catches the ~25 % named cells is not
    enough.
- **Coordinates:** derive from prjxray's tilegrid and
  `constraints/pynq_z1_hdmi.xdc`:
  - the capture logic in a compact rectangle beside the HDMI I/O banks
    and its MMCMs, sized for ~60–70 % of its ~7.7k positions. Today it is
    a strip at grid x ≈ 48–79, y ≈ 0–108;
  - the core in the rest, including the right-hand block (x ≈ 136–183,
    y ≈ 0–103) that is empty today.
- **Check on the VM (minutes):** place `hdmi_capture_top` (or the mode A
  capture top `rtl/hdmi/tools/area/cap_modea_top.v`) alone with its
  region: every `b.` cell inside, timing as without the region.
- **Gate (combined, in phase B):** `clk_px` ≥ 155 MHz and `clk_sys` ≥
  130 MHz after placement, `clk_core` no worse than without regions.

#### A3: a real per-bin density target (fork)
- **Change:** make HeAP's density setting mean a fraction of LUT
  positions on xc7. Either correct the LUT bel capacity the spreader uses
  (count positions, not 5LUT + 6LUT bels), or add an explicit option
  (`-o lut-density=0.72`). Keep the default behaviour unchanged.
- **Target:** ~70–75 % of positions per bin. With 61.6 % of the device
  occupied, that makes the placer use the empty right-hand block.
- **Check on the VM (core alone, ~30 min, once per setting; at most 3
  runs):** place Run 4's or run 6's core netlist with `--no-route
  --write`, then `pnr_index.py` + `lut_density.py`. Pass: no occupied bin
  above ~80 %, and the right-hand block in use. Also record the
  post-placement Fmax against the 0.5 run (69.51 MHz for Run 4's
  netlist).
- **Optional, needs the user's OK (~2.5 h on the VM):** the same check on
  the combined netlist with A2's regions. It gives phase B's first
  answer early.

#### A4: core timing margin and fanout (RTL, bit-exact)
- **Goal:** `clk_core` ≥ ~82 MHz after placement at the spread density, so
  the routed figure clears 71.67 MHz with margin. The measurement comes
  in phase B; here the proxies are yosys `ltp` per module and fanout
  counts in the synthesised netlist.
- **Changes**, each with its bench, broken-variant check and the 54-case
  A/B regression (identical streams, reconstructions and cycles):
  - **`s2_ldc` `hcol` / `hrow` / `rnd`:** per-consumer-group copies. These
    registers came from the run-5 fix and now top the overuse list.
  - **`s1_sad64` `in_tag[5]`, `p_refwin` `l4_s`:** copies per group.
    `l4_s` cost +255 LUT when tried in yosys alone, so re-check it with
    explicit FDRE copies as in `p_refwin_rep`.
  - **CAVLC V→S** (28 of Run 4's worst paths, −1.94 ns): still open. A
    pipeline stage is allowed where S3's cycles/MB stay flat.
  - **`ly_tag_out`, `s1_row`, `u_mc.ca`:** split the LUT-RAMs they address
    into banks with one address copy each. This changes ports of
    `p_s1`/`p_me`/`p_refwin` and their bench harnesses; do it last.
  - **Capture side:** `aud.a.rst_dec` and `dec.ecc.done` are high-fanout
    nets in the hot region, and the `hdmi_audio` tap pipeline registers
    start the worst `clk_px` paths. Register copies, and one more tap
    pipeline stage if the audio path's latency allows it; check all
    `sim/hdmi` benches. The passthrough itself must not change.
- **Gate:** `ltp` no worse per module, the regression identical, area not
  up (rerun `rtl/top/area.sh`, pack-only).

#### A5: front-end area budget
The draft top lacks Phase 7's colour converter, raster→MB writer, feeder,
two AXI masters and the NAL writer. Closing the draft and then failing
with the real design would repeat this whole exercise.
- Estimate their area from PLAN.md §9 and a quick RTL sketch. Prefer DSP48
  for the colour matrix and block RAM for the FIFOs: both are plentiful,
  LUTs are not.
- Add a stand-in of that size to the draft top (or the real blocks, if
  they exist by then), behind a parameter, so phase B measures both.
- Also add the small bring-up status path for `DEBUG=0` (iii5 in
  `07-capture-area.md`, ~+150 positions; a few GP0 words printed by the
  pump also work). The board check in phase B needs lock and error flags.

#### A6: prepare the host package (end of phase A)
- Resynthesise the combined design with A4 and A5
  (`rtl/top/area.sh STAGE=synth`), pack-only check with the new fork
  binary.
- Build `cp15.tgz` with `make_package.sh`: `FLOW=reload`, the fork binary
  with A1–A3, `-o carry-trim=on`, regions from A2.
- **Placements** (each placed once, then routed by every router variant):
  density target 0.75 / 0.70 / 0.65 of positions, with regions; one at
  0.70 without regions as the control.
- **Router variants per placement:**
  - `--router2-cong-mult 0.5 --router2-bb-expand-max 3`;
  - `--router2-cong-mult 0.5 --router2-bb-budget`;
  - the default router, as the baseline;
  - one with `-o carry-di-bypass=fit` (needs its own placement: it changes
    packing).
- Dry-run the package on the VM with the carry test design, as before.
- Tell the user it is ready, with the expected run time.

### Phase B: on the user's host, when it is free

#### B0: read what the host already has
- V3's `out/` (beta 0.4, bounded router) when the user brings it. Record
  its post-placement clocks and router curve in `07-results.md`. It tells
  how far spreading alone gets with the old flow.

#### B1: run `cp15`
- **Gates, per placement:**
  - after placement: `clk_px` ≥ 155 MHz, `clk_sys` ≥ 130 MHz, `clk_core`
    ≥ ~82 MHz; no occupied bin above ~80 %;
  - routing: an overuse floor below ~3k and falling at iteration 15, or
    routed to 0.
- A floor near 12–14k again means density is still not relieved: go to B2
  before more router work.
- If timing passes after placement but fails after routing by a few
  percent, feed the routed critical paths back into A4.

#### B2: more area, only as far as B1's gate needs it (no function change)
Ordered by saving per risk. Each is bit-exact or a pure re-implementation,
with numbers from pack-only runs (`rtl/top/area.sh`). The RTL work runs on
the VM.

| candidate | est. LUT positions | notes |
|---|---:|---|
| LUT-RAM → block RAM for the remaining large buffers | ~1,000 of 1,894 LUT-RAM sites | about 80 of 140 RAMB36 are free; registered outputs help timing; +1 cycle only where the schedule allows (as A1 of Phase 6b did) |
| Small adders into free DSP48E1s in SIMD mode (4 × 12-bit per DSP) | up to ~2,000 | 195 DSPs are free; candidates are the SAD pair/quad adders (9–11 bit). **Check first** that nextpnr-xilinx packs and prjxray writes `USE_SIMD`, and that the route to the DSP columns doesn't cost more than it saves |
| Carry-out routed straight out of the slice (`OUTMUX.CY`) instead of a feed-out position | 100–600 | fork packer change; new routing path, so it needs its own board test |
| `rx_lane_align` shared `tok` counters; HDMI 16/32-bit counters narrowed | ~300 | `sim/hdmi` benches + the lane-align equivalence bench |
| Capture: narrower counters (ii5), AVI bits kept (ii6) | ~100 + FFs | from `07-capture-area.md` |

**Gate:** rerun B1's best variant after each batch; stop when it routes.

#### B3: the bitstream
- One full-flow run (not reload) of the winning settings.
- **Routed** timing on every clock in the table at the top; hold fix
  clean.
- Bring back `top.fasm`; on the VM run `fasm2frames` and `xc7frames2bit`
  (as `rtl/hdmi/build.sh` does).
- **Board check (user):**
  - passthrough locks and looks right on the TV; rescan and replug work;
  - the status path from A5 reads lock and zero errors;
  - load the known-good passthrough afterwards
    (`build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`, backup
    in `hdmi_passthrough_top.known_good_0534/`).
- Record the run in `docs/phases/07-results.md`, tick Phase 6b's last exit
  item, and point the user to the bitstream.

## Order and effort

| step | where | effort | depends on |
|---|---|---|---|
| A1 delay matrix on reload | fork, VM | 0.5 day | – |
| A2 soft regions | fork, VM | 1 day | – |
| A3 density target | fork, VM | 0.5–1 day | – |
| A4 timing + fanout | RTL, VM | 1–2 days, parallel | – |
| A5 front-end budget + status path | RTL, VM | 0.5 day | – |
| A6 host package `cp15` | VM | 0.5 day | A1–A5 |
| B1 `cp15` run | host | one evening: ~1–1.5 h per placement, then routing | A6, host free |
| B2 more area | RTL/fork, VM | as needed | B1's gate |
| B3 bitstream + board | host, VM, board | 0.5 day | B1 routed |

## Risks

- **Regions fight the placer.** A capture rectangle that is too small or
  badly placed makes legalisation slow or worse. Start loose (~60 % full).
- **Anonymous cells.** Most LUTs and flip-flops have no hierarchical name
  after `synth_xilinx -flatten -abc9`. A2 has to solve the matching, or
  the regions catch too little.
- **Spreading costs core timing** (seen: −15 % from beta 0.5 to 0.45,
  though that placement also stretched everything into the bottom rows).
  A4 has to pay for it; B1's gate needs both numbers.
- **Router2 may keep a floor even at ~70 % per bin**: LUT-pin contention
  is 39 % of the overuse. `carry-di-bypass=fit`, fewer high-fanout nets
  and B2 are the levers; an input-pin-aware placement cost would be new
  tool work.
- **Fork-built images on the board.** One T2 build gave a bad picture.
  If the final bitstream shows it, rebuild with `-o carry-di-bypass=fit`
  and compare; investigate the TX path then.
- **Host time is scarce.** Phase B gets one package with every variant,
  not a series of small ones; A6's dry run has to catch script problems
  first (the 25-min stall rule cost one night).

## Not in this plan (function or plan changes: the user's call)

Only if the steps above fail, and only on the user's decision:
- a fixed or pump-side EDID instead of `edid_proxy` (~1,250 positions);
- a slower eye scan (~800), detect-only packet ECC (~200);
- 1080p30 as the clock target: it only helps once the design meets
  timing, and it frees no area by itself;
- a narrower core (2-wide transform): weeks of redesign and
  re-verification.
