# Place and route on the PYNQ-Z1: tips and tricks

What we learned getting mode A (H.264 + capture + 1080p60 passthrough, ~65 % of the
xc7z020's LUT positions, 82 DSPs) to route and meet timing with the open flow, distilled for
whoever does the next bitstream. Sources: `docs/phases/07-results.md` (cp15–cp29),
`vendor/nextpnr.md` (every fork branch with its evidence), `docs/prompts/orchestrator-HANDOVER.md`
§4, `docs/phases/03-dropout-survey.md` §8. Figures are measured unless marked otherwise.

## 1. The flow at a glance

```
yosys synth_xilinx -flatten -abc9  ->  nextpnr-himbaechel (our fork, xilinx uarch)
  ->  FASM  ->  fasm2frames (prjxray)  ->  xc7frames2bit  ->  .bit
```

- **Netlists:** `TOP=mode_a_top STAGE=synth OUT=build/areafix/<name> CORE_DEFS='-DSAD_DSP -DPACC_DSP'
  rtl/top/area.sh` (~3.5 min on the VM, ~1.3 GB), then
  `cat constraints/pynq_z1_hdmi.xdc rtl/top/pynq_z1_mode_a.xdc > <dir>/top.xdc` (STAGE=synth does not
  write it). Small designs: `rtl/hdmi/build.sh <top>` (`OUT=`, `NEXTPNR_HIMBAECHEL_BIN=`).
- **Where it runs:** small designs (passthrough, capture-only tops) place and route on the dev VM
  (10–25 min). The full mode A design and the core alone **never** on the VM (hours, memory): they go
  to the user's host as a package (§6). The VM is shared and has OOM-crashed twice: one heavy job at
  a time under `flock build/todo_heavy.lock`, MemAvailable ≥ 2 GB, `nice -n 19`.
- **Bitstream gate:** `rtl/top/bitstream.sh <results dir> <job>` refuses unless routing reached 0
  overused wires and every clock meets its target (§3.1). It writes `build/bit/<results>-<job>/`.
- **Binaries:** the main repo pins the fork commit (`pynq/install.sh` NEXTPNR_FORK_HASH; today
  `sa-region-window` 4ed0f189). Host binaries are built separately (§6.3). The original openXC7
  nextpnr is `pynq/opt/bin/nextpnr-himbaechel.orig`; `rtl/hdmi/build.sh` uses whatever is on PATH
  (the fork) unless told otherwise.

## 2. The device, as the placer and router see it

- **Totals:** 53,200 LUT positions (6LUT + 5LUT share one), 106,400 FFs, 140 RAMB36, 220 DSP48E1.
  Carry chains start only in the first slice of a CLB tile: **6,650 chain sites**, not 13,300.
- **Grid:** x 0–187, y 0–157 in nextpnr tile coordinates (`NEXTPNR_BEL` is `X<x>Y<y>/SITE.BEL`; a
  himbaechel `BelId` is `(tile, index)`: a tile number, not x/y; `-o place-from` files use it as is).
- **The PS7 hole:** no fabric at x < 53, y < 105. The PS7 cell sits at about (32, 51); its GP/HP ports
  enter around x 50–57. Logic squeezed into the pocket under it (x 0–57, y 105–157) talks to the rest
  through a narrow band: cp25's congestion was traffic between that pocket and the band above.
- **LUT columns are sparse:** in the core area they are at x 10, 13, 14, 17, 23, 24, 30, 33, 34, 37,
  43, 44, 50, 53, 54, 57, 63, 64, 70, 73, 74, 77, 78, 81, 83, 89, 92, 97, 99, 102, 103, 106, 107, 110,
  112, 115, 116, 119, 120, 123, 128, 129, 132, 133, 136, 142, 143, 149, 152, 153, 156, 162, 163, 169,
  172, 173, 176. Between them sit BRAM, DSP, clock and interconnect columns. **A region edge often
  has no LUT site within 2 tiles** (§4.3).
- **BRAM/DSP columns the core uses:** BRAM at x 19, 48, 59, 93, 138 (the window cache wants 59 and
  93, 50 sites over y 0–129); DSP at x 28, 39 (the pocket) and 68.
- **IO / clocks:** the HDMI pins are fixed by the board (`constraints/pynq_z1_hdmi.xdc`); the RX MMCM
  is reprogrammed at run time over its DRP for each TMDS clock class (`rx_clock_ctrl`,
  `check_mmcm_drp.py` checks the tables against the FASM). One sysclk MMCM makes 200 MHz (IDELAYCTRL)
  and `clk_core` (VCO 1075 = 125 × 43 / 5; / 5.375 = 200, / 15 = 71.67).

## 3. Timing

### 3.1 Targets and the clocks of v0.1

| Clock | Target | cp29 E5 after placement | routed | loss |
|---|---:|---:|---:|---:|
| `clk_core` (H.264 core) | 71.67 (1080p60 group average + 10 %; 63.31 = 1080p60 without margin) | 85.11 | **74.88** | −12 % |
| `clk_px` (HDMI RX, audio, front end) | 148.5 | 201.37 | 174.67 | −13 % |
| `clk_sys` (EDID proxy, eye scan) | 125 | 163.37 | 133.46 | −18 % |
| `tclk_g` (passthrough TMDS) | 148.5 | 471.70 | 457.88 | −3 % |
| `aclk` = FCLK0 (PS side) | 90.91 (or down to 71.43, PLAN §13) | 100.63 | 83.02 | −17 % |

- **Rule of thumb: aim for ≥ 12–18 % margin after placement.** Routing is 60–80 % of every critical
  path; distance and fanout decide timing more than logic depth.
- **FCLK0 is a pump setting, not a P&R target:** the pump sets IO PLL / n at boot (`sw/pump/clk.h`;
  v0.1 runs / 13 = 76.92 MHz). `bitstream.sh` names the divider when aclk misses 90.91.
- **Seed variance:** `clk_sys` and FCLK0 move ±5–10 MHz between routes with no logic change; judge
  small designs on two seeds.
- **DSP timing:** the chipdb must carry the DSP48E1 SDF fragments
  (`build/chipdb/chipdb-xc7z020clg400-1-dspsdf.bin`); the log then says "DSP48E1 timing: X-Ray SDF,
  168 fragments, slow-corner derate 1.070". Before cp24 the chipdb had no DSP arcs at all and every
  clock figure ignored every DSP path. `-o dsp-timing=sdf|cal`, `-o dsp-timing-derate=F`.
- **Fork vs original nextpnr:** same placement, fork router: 174/140 MHz (clk_px/clk_sys) against the
  original's own full flow 162/133 on the passthrough. The fork's timing model is not stricter; when a
  fork build misses, look at its placement (03-dropout-survey §8.x).
- **What the pinned fork (4ed0f189) does not time** (found 2026-12-16; fixed on fork branch `cp35-nextpnr`,
  first used in cp35): the **PS7's AXI/EMIO pins** (no PS7 variant in the chipdb: every path into or out of
  HP0-3/GP0 was ignored; X-Ray's `PSS2.sdf` has the data, `-o ps7-timing=xray`, default on; on P7m it exposed
  a 12.2 ns PS7 → `p_refwin` path over 89 tiles: clk_core 87.98 → 85.93 after placement), the **OSERDESE2 /
  ISERDESE2 fabric pins** (`-o serdes-timing=ds187`, default on; DS187 -1 figures, two stand-ins), and the
  **clock tree** of this die (no measured insertion delay: skew between rows/trees unmodelled; measured on
  the board with carry-chain TDCs: row Y1 → Y2 = 120 ± 16 ps, Y0 → Y1 ≈ 0; `clock_tree.cc` entry, 71f9a5cf).
  Images routed before cp35 were blind to these paths; when a gap is suspected, check the chipdb's timing
  variants (`xilinx_gen.py` `add_cell_variant`) for the cell type: a cell with none is TMG_IGNORE on every port.
- **Enabling the clock-tree model also turns on `bram-place`** for the die ("dies with measured clock delays
  only"): a block-RAM re-placement pass never run on mode A. cp35 compares `-o clock-tree=on -o bram-place=on`
  with both off; `-o place-from` refuses placements once bram-place moves BRAMs.
- **Clock buffer ratings (DS187, -1):** BUFG 464 MHz, BUFIO 600, BUFR 315; OSERDES DDR 950 Mb/s. HDMI's x5
  serial clock is 742.5 MHz at 1080p60: on a BUFG it is 60 % over (TV drop-outs only in busy mode A images);
  cp35 moves it to a **BUFIO + BUFR / 5**. On the xc7z020 **only an MMCM reaches BUFIO/BUFR** (PERF lines; a
  PLL can't), and the zynq7 chipdb had **no BUFR bel** until `site_type_BUFR.json` was added (meta fork, chipdb
  `…-dspsdf-bufr.bin`; `.place` bel indices shift: re-dump). From cp35 clk_core comes from the bank-35 PLL at
  **71.43 MHz** (VCO 1000 / 14; IDELAYCTRL ref exactly 200.0).
- **Unconstrained clocks** (the JTAG TCK of BSCANE2 chains) are timed at `--freq`; harmless.
- **Encoder clock budget:** at 71.67 MHz a 1080p60 frame has 1,194,500 cycles; on the board the
  slowest frame took 1,152,256–1,222,133 (`v_max_cycles`), absorbed by the DDR input buffers
  (`enc_drop_in` 0). A faster clk_core needs a new msys MMCM setting (e.g. VCO 1109.375 / 15 =
  73.96 MHz, IDELAY ref 201.7 MHz); only the MMCM's FASM changes (idea, not done).

### 3.2 Depth and per-endpoint judgement

- yosys `ltp` for a block moves ±2 levels with no logic change (abc9 maps for the block's worst
  delay, then trades depth for area elsewhere; LUT6+MUXF7+MUXF8 counts as 3). Judge a timing change
  per endpoint with `rtl/h264/eval/fanout/wsta.py <cells_sim.v> <netlist.json> [N] [regex]` (the
  cells' `specify` delays, no routing) and a **control synth** (master + a harmless change) for the
  noise floor. A harmless change that gives a byte-identical netlist is no control: perturb something.
- User rules: a timing fix never deepens logic; area work keeps critical and near-critical endpoints
  no slower (endpoints within 15 % of the block's worst).
- Synthesising a module alone tells you whether a change touched an endpoint: in fe_afifo alone the
  read side got faster while inside fe_video abc9 remapped it 67 ps slower.

## 4. Placement

### 4.1 Settings that work (mode A)

`--placer-heap-beta 0.5 -o heap-patience=15 -o lut-density=0.72` plus regions (§4.2):
- **`-o lut-density=F`** (0.3–1): a real per-tile LUT-position target for the spreader, the strict
  legaliser and the refinement (`-o lut-density-limit=off|singles|all`, default singles: limiting
  clusters spreads FF control sets thin; `-o lut-density-spread=G`). 0.72 took the core's bins from
  80–100 % to 50–80 %. It does not fix through-traffic (§4.4).
- **`-o heap-patience=N`**: iterations without a better legal placement before HeAP stops (default
  5; 15 gives the noisy legal wirelength room). P5 stopped at iteration 37 with its best at 22.
- **`--placer-heap-beta 0.5`**: the arch default when the option is absent (command.cc stores 0.9;
  the xilinx uarch maps it to 0.5).
- **`-o carry-trim=on`**: drops the dead MUXCY/XORCY positions yosys pads every `$alu` with (−2,000
  LUT positions on the core). Always on. `-o carry-di-bypass=fit|always` (default always) chooses
  where a carry DI comes from; `fit` only uses the bypass where the 5LUT can't hold DI.
- **`--freq 90.91`**: times the clocks the XDC doesn't (FCLK0) at the FCLK0 target.
- **`--timing-allow-fail`**: always, so a run reports instead of stopping.

### 4.2 Soft regions (`-o region=<prefix>:x0,y0,x1,y1`)

- Repeatable; the longest matching prefix wins; `<prefix>:none` exempts a sub-hierarchy. Cells are
  matched on the packed netlist by name, by a net they drive, then by their neighbours (anonymous
  `$abc$…` LUTs). `-o region-labels=FILE` dumps the matching; `rtl/h264/eval/floorplan/check.sh
  <plan> <netlist>` runs nextpnr up to the matching and stops (seconds; allowed on the VM).
- **Soft:** CLB, BRAM and DSP cells of the prefix are constrained; other cells may still be placed
  inside, and a few constrained cells may end up outside (reported "N constrained cells were placed
  outside the rectangle"). That is allowed, and it is what triggered the refinement hang (§4.3).
- **What paid off:** the capture side in its own rectangle (`b.` and `fe.` at x 119–183, y 0–103:
  +23 % clk_px the first time). Core floorplan plan B (one region per large block) took router
  overuse from a 5,055 floor (cp25, no core regions) to 691 (cp26 EB); plan D93 (B + `ps.cap.` in the
  capture rectangle + `enc.seq.` beside `u_win` + `u_x`'s region moved off the P cluster to x 93–118)
  routed to 0 in 34 iterations (cp29 E5). Plans live in `rtl/h264/eval/floorplan/plans.py`
  (`plan.py --args <plan>` prints the options; `plan.py <placed.pkl> <plans>` checks capacities).
- **Rules learned:**
  - give every core block a region; **unconstrained logic gets pulled apart** by the regions around
    it (cp26 PB: `ps.cap` spread over x 57–129, aclk fell to 80.8; `enc.seq` 89 tiles from its loads);
  - **don't nest** a small region inside a big one of a different rectangle (plan A: the big one's
    cells took the small one's sites; fixed in the fork, but still bad placement);
  - **don't overlap** two dense regions (plan B's P-cluster/u_x overlap was where the last 700
    overused wires sat); overlapping on a BRAM column only (D93) is fine;
  - keep each region ≤ ~70 % LUT-full, BRAM/DSP ≥ 15 % spare (plan.py checks both);
  - **flip-flop control sets fill a region before LUTs do:** cp33 (capture rectangle 8 rows shorter, D93g, plus
    the full hdmi_diag's 320-bit JTAG register bank) pushed 72-246 capture cells outside in HeAP and two of
    three placements died on a carry chain of *unregioned* logic (`enc.regs.wr_ptr`, `enc.core.st_bits`) with
    no legal site. Keep the capture rectangle at y 0-99 (D93h+) and wide register banks out of it (DIAG = 2);
  - **unregioned carry chains kill HeAP** (cp33 P1/P2, cp36 Pon, cp39 PR and PRr: "Unable to find legal placement"
    for a CARRY4 of `enc.regs` / `enc.core` 32-bit counters after ~800M attempts, 50-85 min in): an unconstrained chain
    may not take sites held by region cells and had no fallback. 74 such chains (214 CARRY4) in cp39_dsp. Fork
    f631bdb2 (cp40-nextpnr) gives them the nearest-free-fit fallback; `--placer-heap-cell-placement-timeout 64` makes
    it come after ~100M attempts. Regions for `enc.regs.`, `enc.core.u_wr.`, `u_cb.`, the core's top level are still
    a TODO (audit B);
  - region prefixes match names exactly: name the cells (`keep`) and pick a prefix that can't also catch
    neighbours through net aliases (`b.txp.oreg_`, not `b.txp.`); check "N of N labelled cells constrained";
  - DSP/BRAM cells named `$flatten\a.\b.\…` (inferred multipliers) may get no label: `audit.py` section A.
  - **`u_cavlc` must not overlap `u_mbw`** (user, 2026-12-16; it may grow, pre-emptively too, if there are no
    second-order problems). Note: since plan B (cp26) and in D93/D93e the S3 rectangles already share x 143–150
    (`u_mbw`/`u_pk`/`u_arb` x 119–150, `u_cavlc`/`u_feed`/`u_sh` x 143–186, both y 104–156); `u_cavlc`'s sits
    in the device's top-right corner (last CLB column x 186, top row ~155), so it can grow only south (into the
    capture rectangle, y ≤ 103) or west (into `u_mbw`). Fill after placement: ~58–60 % (cp31 P7/P8).

### 4.3 Fork fixes you depend on (and their symptoms if missing)

- **Control-set dead end** (fork 87b44d4c, `region-legalise-fallback`): the strict legaliser checked
  a flip-flop's control set before any rip-up, so a slice of another set was never cleared; in a
  dense region every slice holds some set and an FF with a new one has no legal site despite
  thousands free: "Unable to find legal placement for cell … SLICE_FFX in its region … after N
  attempts". Now it evicts a group, and as a last resort places the cell just outside its region
  (log line `legaliser fallback: …`). Reproduced on plain upstream with hard regions (parallel-nextpnr
  `fix/heap-ctrlset-evict`, PR draft 14).
- **Refinement hang** (fork 6241cf2d, `sa-region-window`): placer1's `random_bel_for_cell` clamped a
  soft-region cell's search centre to the region edge and, at diameter 1, looped forever when the
  ±2×±1 window held no bel of its type inside the region (a LUT beside BRAM column 93). Symptom: the
  log stops in "Running simulated annealing placer for refinement", one thread at 100 %, forever.
  The window now widens after many misses.
- **`-o place-from=FILE`** (fork 4ed0f189): lines `cell<TAB>tile<TAB>index`; binds a complete earlier
  placement of the same packed netlist and runs only the refinement. Use it to resume a run that died
  in refinement: dump the placement from a core file with `build/p5core/dump_place.py` (gdb Python;
  76,872 cells in 13 s) and refine on the VM (3 min). The packer is deterministic, so names match.

### 4.4 Diagnosing a placement that won't route

- **Through-traffic vs density:** compare the router's congestion heatmap
  (`--router2-heatmap PREFIX`: `hm_congestion_by_coordinate_<iter>.csv` has **one row per x**, columns
  are y) with the LUT density (`collect.sh` summary). cp25's hot rectangle was only 40–60 % full: the
  cause was blocks smeared across the chip, and the cure a floorplan, not density.
- Map hot cells and nets to blocks through the placed JSON: `build/results-cp25-0833/hotmap*.py`,
  `rtl/h264/eval/floorplan/blocks.py` (anonymous cells labelled by the named nets they drive).
- Worst paths: `-o place-metrics=FILE -o place-metrics-paths=200` (detour ratio, long hops,
  reversals); map anonymous `$auto$ff.cc:…slice$N` cells to source through the synthesised netlist's
  `src` attributes (`build/qfix/map.py`).
- **Placement noise is large.** cp29 P5 (plan D93) routed to 0; cp30 P6, the same plan and seed on a
  netlist only a few cells different, stopped at 1,450 overused wires. One failed placement of a plan
  that has routed is not evidence against the plan: try other seeds (`-r` picks a random one and logs it;
  `--seed` is fixed in run.sh's `DEV` and can't be given twice).
- **Re-using a placement after re-synthesis:** the anonymous names change (cp29 → cp30: 46 % survive), so
  `-o place-from` can't be used. `rtl/h264/eval/handoff/seed_from_placement.py OLD NEW OUT` writes a
  `--placer-heap-seed` file (old tile per surviving name, neighbours' median for the rest). Legalising it
  as it is (`--placer-heap-legalise-only`) gave a poor placement (wirelength 2.71 M vs 1.57 M fresh,
  clk_core 45.66 after placement); a full HeAP solve from the seed is cp31 PH (untested).
- **Cells the region matcher misses**: names like `$flatten\enc.\core.\u_win.$…$mul$N` (DSPs yosys made
  from a multiply) are matched only through their nets; two of u_win's `div3` DSPs never are (labels `-`)
  and land in the far corner, setting clk_core (cp31 P7: 79.47 → 88.14 with them moved). Check
  `labels.tsv` for unlabelled DSP/BRAM cells of a regioned block.
- **Placement what-ifs on the VM** (`rtl/h264/eval/placement/`, README there): `dump.sh` takes any host
  placement's bels (gdb on a reload run), `refine.sh` binds them with `-o place-from` and runs only the
  refinement (~5 min; FOCUS=core puts clk_core's paths first in the metrics), `paths.py` groups a clock's worst
  paths by RTL source and region label, `edit.py` moves cells (e.g. a stray DSP into its column) for the next
  refine. P7 → P7m (two DSPs moved): clk_core 79.47 → 88.14 after placement.
- **Pre-flight audit before every package**: `rtl/h264/eval/floorplan/check.sh <plan> <netlist>` then
  `rtl/h264/eval/floorplan/audit.py <labels.tsv> <synth top.json>`: (A) DSP/BRAM/LUT-RAM of regioned blocks
  left unlabelled, (B) blocks mostly unlabelled (unconstrained: pulled apart), (C) registers/DSPs/BRAMs held in
  another region than most of their loads (cp31 E8: a core reset synchroniser inside the capture rectangle).
  Every routed clk_core limit so far was one of these, not logic depth. Exit status 1 on A or C.

## 5. Routing

- **router2 with `--router2-cong-mult 0.5 --router2-bb-budget`** is the setting that routed (cp26 EB:
  691 overused at iteration 27; cp29 E5: 0 at 34). Faster present-cost growth or no box budget did
  worse on the same placement (cp27: growth 2.0 → 2,762; 1.0 → 1,935; 0.5 without the box budget →
  2,935). `--router2-bb-budget-max N` (default 60) is the loosest box for a slack net.
- **Slower growth + timing-driven rip-up is the current best** (cp37/cp38, plan D93j, cp36 Pof): growth 0.25 +
  box budget routed in 95 iterations (R25: clk_core 73.17, clk_sys 125.99) where 0.5 diverged after 403 overused wires
  (cp36 Eof) and 0.35 after 173 (cp37 R35); adding **`--tmg-ripup`** (cp38 C25t, 142 iterations, 57 min) gave clk_core
  **77.38**, clk_sys 141.20, clk_px 174.67 on the same placement. Asking for faster clocks alone (XDC
  `create_clock` on `b.mcore.ccore_u` / a shorter sysclk period) changed nothing: C25 = R25 and P77 = Pof bit for bit.
  Use run.sh's stop rule `slow` (16 rising iterations, < 500 by 80, cap 250) with slow growth.
- **parallel-nextpnr's router2 speed-ups** (defaults in our fork since 286bb6a6):
  `--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2
  --router2-spec-batch 8` (~2.6× on cp23's congested state). `--threads 4` alone, 2 when several jobs
  share the host.
- **Reload flow:** route a shipped placement with `--no-pack --no-place --json placed.json`. The fork
  builds the delay matrix for a reloaded design (878a25e); the original binary does not, and it also
  times every clock at 100 MHz on a reload. **Reloading a routed JSON aborts in both binaries**
  (std::out_of_range): keep placed JSONs, not routed ones, for re-timing.
- **Stop rule** (`run.sh`): a router is stopped when overuse rose 8 iterations in a row; plateaus show
  as a slow decline (cp25: −100/iteration at 5k). `STALL_ROUTE_MIN` (minutes without log output) must
  exceed the longest iteration (cp23's E0 was killed mid-iteration at the 180-min default; we use
  1440).
- Typical: E5 iteration 1 at 80k overused wires, 0 at 34, 17 min on the host (4 threads), 2.6 GB.

- **`-o timing-opt=R`** (upstream timing-driven placement): no gain on P7m at radius 2 (the limits are
  100-tile hops, it moves cells ≤ 2 tiles); radius 4 crashes (`relptr.h:56`).
- **VM routes:** never hold a heavy-lock slot for a route that doesn't converge (a 2-hour clk_skew route held
  every agent's jobs): stop after ~20-30 min and make the design smaller.

## 6. Host packages

### 6.1 Making one

`rtl/h264/eval/handoff/make_cpNN.sh` (latest: make_cp29.sh) wraps `make_package.sh`:
- variants file columns: name, clock, stop rule (`place` = placement-only job, `rule`, `stopN`),
  router args, placer args, expected iteration-1 overuse, **placement it routes** (7th), **group**
  (8th; no job starts while one of a lower group is queued); `GROUP_PARALLEL` "0 1" makes group 0 run
  alone; `PARALLEL` caps all jobs;
- `PLACED="NAME=path"` ships a placement as `out/NAME/placed.json` (`SKIP_PLACE` follows);
  `CHIPDB=` picks the chipdb (the DSP-SDF one);
- the user's habit: the single most likely attempt first and alone, then experiments 4 at a time.

- **Before every package** (VM, minutes): `rtl/h264/eval/floorplan/check.sh <plan> <netlist>` (with
  `BIN=`/`DB=` for a new toolchain) and `audit.py <labels.tsv> <synth top.json> --plan <plan>`. Heavy VM jobs
  go through `build/heavy.sh` (two lock slots, the second only with ≥ 2.5 GB free).

### 6.2 Running and resuming

- `STALL_ROUTE_MIN=1440 ./run.sh` (screen session `cp-<tag>`), `./collect.sh` any time (its table: Fmax per clock, core / pixel / aclk / sys, after placement and routed, `!` = below target; `TABLE_ONLY=1 DIR=<unpacked results> rtl/h264/eval/handoff/collect.sh` prints it for old results) → the one
  `results-<tag>.tgz` to bring back (unpack under `build/`, never into `build/handoff/`).
- **Resume after a shutdown:** `VARIANTS="<jobs not done>" ./run.sh`: a finished placement job
  (`out/X/exit` = 0) is reused, killed jobs start from scratch; close a stale screen session first.
- **A job that hangs:** take a core dump (gcore) and bring it back; the host binary keeps its debug
  info, so `gdb <binary> <core>` gives a full backtrace (§4.3).

### 6.3 Host binaries

`build/nextpnr-cpNN/build_host.sh` (copy of `rtl/h264/eval/handoff/build_host_nextpnr.sh`): the
host is a Hades Canyon NUC (Kaby Lake, GCC has no kabylake target): `-O3 -march=skylake
-mtune=skylake`, LTO, TCMalloc (`-ltcmalloc_minimal`), debug info kept, empty Xilinx device list
(the chipdb ships separately). Regenerating a chipdb with the venv's CPython (`build/chipdb-bufr/gen.sh`,
the dspsdf recipe) took 77 s on 2026-12-16; only pypy runs were heavy. Generate new files next to the old ones,
never overwrite. A from-scratch LTO build
takes 4–60 min on the VM depending on what is cached; `--version` is the smoke test. FMA
non-determinism is accepted (user).

## 7. yosys and the RTL

- **`opt_merge` merges identical flip-flops**, `keep` notwithstanding. Register copies for fanout
  must be FDRE primitives under `SYNTHESIS`, or registers with a different D function that produces
  the same sequence (handover §4.2 lists the copies that must stay).
- **A state register with an init value is not recoded** to one-hot: write one-hot yourself
  (`edid_proxy` `mst`: clk_sys 101–123 → 142–143 MHz).
- **A register with two clears costs a LUT per bit**; give counters a single synchronous clear.
- **Every `$alu` becomes whole CARRY4s** (use carry-trim); small adders as bit tests or comparisons
  save chain sites (§4.2 of the hand-over: clips as bit tests, pair sums without sign chains).
- **Shift operators** for word selects can cost hundreds of LUTs where a flat per-word select doesn't
  (`l4_s`: +257 LUT).
- **DSP inference:** `SAD_DSP`, `PACC_DSP` move SAD/accumulator adders into DSP48E1 SIMD. yosys
  `xilinx_dsp` asserts in the abc9 + flatten flow for some patterns (PLAN TODO, bea944a). Use the DSP's
  own A/B/M/P registers (PREG=1) to break long paths into and out of DSPs.
- **CARRY4 as a delay line** (agent C, clk_skew): abc9 dissolves instantiated CARRY4s into LUTs; a `keep`
  CARRY4 breaks the fork's carry packer (XORCY ports on deleted nets); identical chains are merged by
  `opt_merge`. What works: the chain as an adder with kept per-bit operand flip-flops.
- **Constant multiplies on narrow operands** become unregistered DSPs that may escape their region (p_refwin
  `div3`): a 7-bit table is cheaper and stays put (f0c7f11).
- Design rules that bit us: an adder in front of a registered flag (fe_afifo `full`: compute both
  outcomes from registers, select with the late input); a high-fanout reset or snapshot enable routed
  across a region (register it locally: 0314962).

## 8. Board, JTAG and host quirks (mode A)

- Board in **JTAG boot mode** (JP4). Sequence for a PS7 design: OpenOCD `ps7_pre_config; ps7_init 0`
  (PL fenced and held in reset) → openFPGALoader → OpenOCD `ps7_post_config`, pump into DDR at
  0x04000000, start (`tools/boardtest/modea.tcl`). **Power-cycle before loading a PL-only bitstream
  over a running PS7 design**: otherwise CPU debug wedges until a power cycle.
- OpenOCD prints the value of each `-f` script's last command (a `proc` returns its name): end
  scripts with `set _quiet {}`.
- openFPGALoader needs libftdi1, libgpiod, hidapi and libusb: the board-test package bundles them.
- Network: board 192.168.2.254/24 (pump `sw/pump/app.h`), host 192.168.2.100; the host firewall
  must accept UDP 5004 from the board; `net.core.rmem_max` ≥ 32 MB for ≥ 100 Mb/s.
- The PC's HDMI source behaviour matters: it switched to 1080p24 during playback (refresh-rate
  matching), sent full-range RGB unlabelled (now `in_range=full`), and sends no audio while a still
  image is shown (the pump now sends silence).
- Diagnostics: `jtag/bringup.sh hdmist` (status words, no halt), pump `status` over UDP
  (`mirrorctl status`), UART0 on `/dev/ttyUSB1` (115200), `tools/boardtest/run.sh` for the whole loop.
