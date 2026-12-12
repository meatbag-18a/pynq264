# Session prompt: placement, routing and timing closure of the mode A design

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`), board PYNQ-Z1 (XC7Z020-1CLG400C). Your job
is to get the **combined mode A design** (HDMI passthrough + capture + the
H.264 core, 1080p60 clock target) placed, routed and meeting timing with the
open toolchain, **without removing or changing any function**, and to
deliver a bitstream.

Written 2026-12-12, at the end of the session that ran closure-plan steps 1
to 4 and package CP14. Read `CLAUDE.md` and
`docs/prompts/orchestrate-phase-7.md` first: the user preferences, machine
rules and subagent rules there all apply. This file adds what was learned
since and the plan from here.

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
- **Area after the cuts:**
  - pack-only upper bound: 37,525 LUT positions, 70.5 %, with
    `-o carry-trim=on`. It was 87.8 %, where HeAP never finished an
    iteration.
  - placed: **32,752 positions, 61.6 %** (CP14 V5).
  - 58 RAMB36 + 3 RAMB18, 25 DSP of 220, 2 MMCM.
- **Placement now completes** (CP14 V5, `--placer-heap-beta 0.45`: 15 HeAP
  iterations, 2 h 14 min on the VM).
- **Post-placement timing** depends on the placer density setting:

  | variant | beta | `clk_core` | `clk_px` | `clk_sys` |
  |---|---|---:|---:|---:|
  | V1 (user's host) | 0.5 | 80.26 MHz | not read back yet | not read back yet |
  | V5 (VM) | 0.45 | 72.93 (pass) | **131.0 (fail)** | **112.9 (fail)** |

- **Why the capture clocks fail (V5):** distance, not logic depth.
  - The 200 worst `clk_px` paths have a mean start-to-end distance of 159
    tiles and a median detour of 1.08: straight but very long.
  - 473 connections fail, with a mean length of 75 tiles.
  - They start at the `hdmi_audio` tap pipeline registers
    (`hdmi_audio.v:96`), `hdmi_pkt_ecc`, `hdmi_pkt_parse`, and a register at
    `hdmi_rx_board.v:116`.
  - The capture logic is scattered over the die among the core's cells.
    Alone, the capture design made 158.8 and 129.0 MHz.
- **Routing still diverges with the default router** (CP14 V5).
  - Overused wires: 86,849 → 38,259 → 21,813 → 15,782 → 13,932 →
    **13,898 (iteration 6)**, then up to 24,164 at iteration 14.
  - At the floor, 39 % of overuse is on LUT input pins and 43 % on
    SINGLE/DOUBLE wires; long wires are under 6 %.
  - It is concentrated in the lower third of the occupied block (8×8 bins
    at grid y ≈ 64–104).
  - Nets with the most overuse:
    - `u_x.u_ldc.hcol` / `hrow` (registers added in the run-5 timing fix);
    - `u_s1.u_sad.in_tag[5]`;
    - `u_win.l4_s[2:1]`;
    - `u_x.u_ldc.rnd`;
    - on the capture side, `aud.a.rst_dec` and `dec.ecc.done`.
- **Router settings** (cp12f, core alone): `--router2-cong-mult 0.5
  --router2-bb-expand-max 3` lowered the floor 18 % but flattened. The
  clock target makes no difference while timing fails (criticality is
  relative to the worst slack).
- **Local density is the driver.**
  - Run 4's core at 56.9 % of the device sat at 90–100 % of LUT positions
    in almost every occupied 8×8 bin, with the PL strip below grid y ≈ 120
    nearly empty.
  - HeAP's spreader counts the 5LUT and 6LUT bel of each position, so
    `--placer-heap-beta 0.5` means 100 % of positions per bin.
  - Lower beta spreads more (V5's first router iteration had 11 % less
    overuse than V1's) but costs core timing (80.3 → 72.9 MHz).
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
- **Not yet read:** CP14 V1–V4 from the user's host (`cp14.tgz`; V1 was
  killed by the old 25-min stall rule, fixed in `run.sh` 21e1164). Their
  router curves and V1's capture clocks may change the order below.

## What still blocks closure

1. **Capture logic is not kept together**, so the capture clocks fail and
   capture nets cross the core's congested area.
2. **The placer fills positions to ~100 % locally** and leaves part of the
   PL empty; the router then lacks LUT-pin and short-wire capacity in the
   hot region.
3. **Core timing margin is thin** once the placement is spread (72.9 MHz
   before routing); routing will cost several percent.
4. **Experiments are slow**: each needs a full placement (15–20 min on the
   user's host, over 2 h on the VM) because a saved placement can't be
   reused.

## Plan

Work in this order. Each step has a gate; stop and report if a gate fails
in a way the fallback under it does not cover. P&R of the combined design
runs on the user's host through hand-off packages
(`rtl/h264/eval/handoff/make_package.sh`: full flow per variant, `screen`
windows, stall and stop rules). The VM does RTL, benches, synthesis and
pack-only. Never run two nextpnr at once on the VM.

### Step 0: read CP14 V1–V4 (no new work)
- Get `out/` and `run.log` from the user's host.
- Record per variant: post-placement Fmax of **all** clocks, the router
  curve, and P's LUT density map (`collect.sh`).
- **Gate:** if a variant routes to 0 overuse with all clocks passing, go to
  step 6 with it. If V1 (beta 0.5) passes `clk_px`/`clk_sys` after
  placement, step 2's capture region still helps routing but is no longer
  needed for timing.

### Step 1: make router experiments cheap (fork, ~half a day)
- **Change:** build the delay matrix in `preRoute` when a pre-placed
  design was loaded (`dm_valid` false, `-o delay-matrix` not `off`).
  File: `himbaechel/uarch/xilinx/xilinx.cc`, next to the existing "loaded
  a pre-placed design" block.
- **Check:** on Run 4's netlist, a reloaded placement's router iteration 1
  must match the full flow's 72,014 overused wires. The cp12/cp12f data
  give both figures today: 98,726 against 72,014.
- **Effect:** `FLOW=reload` in the hand-off runner becomes valid. One
  placement (~20 min on the host) then feeds any number of router
  variants in parallel.
- One commit on the fork branch, carry test rerun, pin bumped
  (`vendor/nextpnr.md`).

### Step 2: floorplan with soft regions (fork + XDC, ~1 day)
- **Change:** a placement-only region option, e.g.
  `-o region=<cell-name prefix>:x0,y0,x1,y1`, repeatable.
  - It reuses nextpnr's `Region` constraint, which HeAP and the legaliser
    already honour and `pr_window_constrain_cells()` already sets up.
  - It leaves out pr-window's exclusivity and routing rules: other cells
    may share the rectangle and any net may route through.
- **Regions to try** (derive tile coordinates from prjxray's tilegrid and
  the pin XDC `constraints/pynq_z1_hdmi.xdc`):
  - `b.` (`hdmi_rx_board`: RX, TX, audio, EDID, capture engine) in a
    rectangle beside the HDMI I/O banks and its MMCMs. Size it for ~60–70 %
    of its positions: the capture design needs ~7.7k positions.
  - `h.` (the core) gets the rest, including the PL strip that stays
    empty today.
- **Gate (placement only, one host run):**
  - `clk_px` ≥ 155 MHz and `clk_sys` ≥ 130 MHz after placement, close to
    the capture design's stand-alone 158.8 / 129.0;
  - `clk_core` no worse than without regions.
- **If the region hurts the core:** shrink or move it; the capture side is
  only ~15 % of the device.

### Step 3: spread the core to a real density target (flow + small fork fix, ~1 day)
- **Change:** make the density setting mean what it says. Either:
  - correct HeAP's LUT bel capacity for xc7 (count positions, not 5LUT +
    6LUT bels) so `--placer-heap-beta` is a fraction of positions; or
  - keep the code and sweep beta 0.30–0.40 (= 60–80 % of positions per
    bin).

  With 61.6 % of the device occupied, a uniform ~70–75 % per bin is the
  target: it uses the empty strip instead of packing the middle full.
- **Variants** (one host package, routed from one placement each, using
  step 1):
  - beta 0.40 / 0.36 / 0.32, each with the two bounded routers
    (`--router2-cong-mult 0.5 --router2-bb-expand-max 3`, and
    `--router2-cong-mult 0.5 --router2-bb-budget`);
  - one run with `--placer-heap-congestion-spread` (openXC7's prototype);
  - one with `-o carry-di-bypass=fit`: fewer nets on the slice bypass
    pins, and it shares LUT pins where the DI net already feeds the S LUT.
- **Gate:** an overuse floor below ~3k and falling at iteration 15, or
  routed. A floor near 12–14k again means density is still not relieved;
  go to step 5 before more router work.
- This step trades core timing for routability, so it depends on step 4's
  margin.

### Step 4: core timing margin and fanout (RTL, bit-exact; parallel to 2–3)
- **Goal:** `clk_core` ≥ ~82 MHz after placement at the spread density, so
  the routed figure clears 71.67 MHz with margin.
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
    nets in the hot region. Register copies; check the `sim/hdmi` benches.
- **Gate:** yosys `ltp` no worse per module, the regression identical, and
  the post-placement `clk_core` figure from the next host run.

### Step 5: more area, only as far as step 3's gate needs it (no function change)
Ordered by saving per risk. Each is bit-exact or a pure re-implementation,
with numbers from pack-only runs (`rtl/top/area.sh`).

| candidate | est. LUT positions | notes |
|---|---:|---|
| LUT-RAM → block RAM for the remaining large buffers | ~1,000 of 1,894 LUT-RAM sites | about 80 of 140 RAMB36 are free; registered outputs help timing; +1 cycle only where the schedule allows (as A1 did) |
| Small adders into free DSP48E1s in SIMD mode (4 × 12-bit per DSP) | up to ~2,000 | 195 DSPs are free; candidates are the SAD pair/quad adders (9–11 bit). **Check first** that nextpnr-xilinx packs and prjxray writes `USE_SIMD`, and that the route to the DSP columns doesn't cost more than it saves |
| Carry-out routed straight out of the slice (`OUTMUX.CY`) instead of a feed-out position | 100–600 | fork packer change; new routing path, so it needs its own board test |
| `rx_lane_align` shared `tok` counters; HDMI 16/32-bit counters narrowed | ~300 | `sim/hdmi` benches + the lane-align equivalence bench |
| Capture: narrower counters (ii5), AVI bits kept (ii6) | ~100 + FFs | from `07-capture-area.md` |

**Gate:** rerun step 3's best variant after each batch; stop when it
routes.

### Budget for the front end (do this estimate before step 6)
The draft top lacks Phase 7's colour converter, raster→MB writer, feeder,
two AXI masters and the NAL writer. Closing the draft and then failing
with the real design would repeat this whole exercise.
- Estimate their area from PLAN.md §9 and a quick RTL sketch. Prefer DSP48
  for the colour matrix and block RAM for the FIFOs: both are plentiful,
  LUTs are not.
- Add a stand-in of that size to the draft top, or the real blocks if
  they exist by then, for the final closure runs.
- **Target:** the final design, front end included, at or below the
  density that routes in step 3.

### Step 6: the bitstream
- One full-flow run (not reload) of the winning settings on the host.
- **Routed** timing on every clock in the table at the top; hold fix
  clean.
- Bring back `top.fasm`; on the VM run `fasm2frames` and `xc7frames2bit`
  (as `rtl/hdmi/build.sh` does).
- **Board check (user):**
  - passthrough locks and looks right on the TV; rescan and replug work;
  - load the known-good passthrough afterwards
    (`build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`, backup
    in `hdmi_passthrough_top.known_good_0534/`).
- `DEBUG=0` has no JTAG status register. Add a small status path for
  bring-up first (iii5 in `07-capture-area.md`, ~+150 positions; a few GP0
  words printed by the pump also work), so the board check can read lock
  and error flags instead of relying on the picture alone.
- Record the run in `docs/phases/07-results.md`, tick Phase 6b's last exit
  item, and point the user to the bitstream.

## Order, effort and what runs where

| step | where | effort | depends on |
|---|---|---|---|
| 0 read CP14 | VM | 1 h | user's files |
| 1 delay matrix on reload | fork, VM | 0.5 day | – |
| 2 soft regions | fork, VM; 1 host run | 1 day | – |
| 4 core timing + fanout | RTL, VM | 1–2 days, parallel | – |
| 3 density sweep | host package | 1 day | 1, 2, part of 4 |
| 5 more area | RTL/fork, VM | as needed | 3's gate |
| front-end budget | VM | 0.5 day | – |
| 6 bitstream + board | host, VM, board | 0.5 day | 3 routed |

Steps 1, 2 and 4 touch different files (fork router/placer, fork placer +
XDC, `rtl/h264`): run them as parallel subagents. One nextpnr at a time on
the VM; every wait loop must test the process by exact name (`pgrep -x
nextpnr-himbaec`): `pgrep -f` matches the waiting shell itself.

## Risks

- **Regions fight the placer.** A capture rectangle that is too small or
  badly placed makes legalisation slow or worse. Start loose (~60 % full).
- **Spreading costs core timing** (seen: −9 % from beta 0.5 to 0.45).
  Step 4 has to pay for it; the gate in step 3 needs both numbers.
- **Router2 may keep a floor even at ~70 % per bin**: LUT-pin contention
  is 39 % of the overuse. `carry-di-bypass=fit`, fewer high-fanout nets
  and step 5 are the levers; an input-pin-aware placement cost would be
  new tool work.
- **Fork-built images on the board.** One T2 build gave a bad picture.
  If the final bitstream shows it, rebuild with `-o carry-di-bypass=fit`
  and compare; investigate the TX path then.
- **The front end adds area** after closure. Budget it before step 6.

## Not in this plan (function or plan changes: the user's call)

Only if the steps above fail, and only on the user's decision:
- a fixed or pump-side EDID instead of `edid_proxy` (~1,250 positions);
- a slower eye scan (~800), detect-only packet ECC (~200);
- 1080p30 as the clock target: it only helps once the design meets
  timing, and it frees no area by itself;
- a narrower core (2-wide transform): weeks of redesign and
  re-verification.
