# Hand-over: nextpnr fork, HeAP patience option and region legalisation

State on 2026-12-13. The work was stopped before release. Nothing is pushed,
the pin is still `95024cd`, the installed binary is still `95024cd`
(`pynq/opt/bin/nextpnr-himbaechel`, sha256 `543a6bbe…`).

- Fork: submodule `pynq/src/nextpnr`, branch `carry-di-bypass` at `95024cd`
  (clean). Provenance and earlier options: `vendor/nextpnr.md`.
- **WIP is on the LOCAL branch `wip/patience-region`** (not pushed), two
  commits on top of `95024cd`:
  - `22b08df7` WIP: `-o heap-patience=N` (task A);
  - `a8b6258b` WIP: region legalisation (task B).
- The same diff: `build/tmp_fork/wip.patch` (not in git).
- Scratch, logs and test binaries: `build/tmp_fork/` (not in git). Helper
  scripts: `build/tmp_fork/scripts/`.

## The two tasks and why

**A. HeAP stops too early.** `common/place/placer_heap.cc`, main loop:
`while (stalled < 5 && solved_hpwl <= legal_hpwl * 0.8 …)`. It ends after 5
iterations without a better legal placement. On the host, core-alone
placements of one netlist (package cp12d) ended at 10 iterations (K72, K78:
67 and 63 MHz) or 28–29 (K50, K65: 80 and 83 MHz): the stop rule's luck is
worth ±15–20 % Fmax. Wanted: an option for the limit, default 5 = unchanged.

**B. `-o region` fails on the combined design.** Package cp14d, jobs D65,
D70, D75, D70X (`build/handoff/cp14d_results/x/out/*/pnr.log`): with
`-o region=b.:128,0,183,103` plus `-o lut-density`, all die in the first HeAP
iteration after 18–25 min: `ERROR: Unable to find legal placement for cell
'…PACKED_CARRY4$' of type 'CARRY4' after 656614442 attempts`. The cells are
capture-side, region-constrained carry chains. Capture alone places fine with
the same region.

## Task A: what is implemented (`22b08df7`)

- `common/place/placer_heap.h`: `int PlacerHeapCfg::patience = 5`.
- `common/place/placer_heap.cc`, `HeAPPlacer::place()`: the loop uses
  `cfg.patience`. Logs `patience: stop after N iterations …` when it is not 5.
  After the loop it always logs
  `best legal placement: iteration #B of I, wirelen = W; stopped <why>`, where
  why is "after the patience ran out", "because the solved wirelength passed
  80% of the legal one" or "after one pass (legalise only)".
- `himbaechel/uarch/xilinx/xilinx.cc`: option `-o heap-patience=N` (integer,
  1 to 1000, else an error), set in `XilinxImpl::configurePlacerHeap`, the
  same way `lut-density` gets there.
- Semantics: N iterations in a row without a better legal wirelength end the
  loop. The placement with the least legal wirelength is kept, as before, so a
  larger N cannot give a worse legal wirelength. The Fmax after refinement can
  still differ either way.

**The other loop condition** (`solved_hpwl <= legal_hpwl * 0.8`) has never
ended one of our runs. In every finished log (4 core runs of cp12d, cp14
P/V1/V3, 7 capture-alone runs) the loop ended with exactly 5 stalled
iterations. The largest solved/legal ratio seen is 0.56 (K50 and K65, at
iteration 28–29), rising about 0.02 per iteration there. So with a large
patience the 0.8 rule would end a core run somewhere near iteration 40–45
(an extrapolation, not measured).

### Task A checks: all PASSED

Binary of exactly this commit's tree: `build/tmp_fork/A/nextpnr-himbaechel`,
sha256 `d69880a76c1555ec5088f96981559db8eb7e96b1a82937623accdb96d90612d8`.

| check | result |
|---|---|
| carry test, no options: frames identical to `95024cd` | PASSED. `cmp build/tmp_fork/ctA_def/top.frames build/tmp_a23/ct_a3_def/top.frames`; run.sh exit 0 (487 s wall, mostly waiting) |
| carry test, `-o carry-trim=on`: frames identical | PASSED. `cmp build/tmp_fork/ctA_trim/top.frames build/tmp_a23/ct_a3_trim/top.frames`; run.sh exit 0 |
| capture alone, no option = `95024cd` | PASSED. Checksum `0xb339144c`, the same as `build/tmp_a23/cap/base.log`; 17 iterations, best 185898 at 12 |
| `-o heap-patience=5` = no option | PASSED. Checksum `0xb339144c`, same Fmax |
| `-o heap-patience=12` no worse | PASSED. 24 iterations, best legal wirelength 185898 at iteration 12 (the same placement kept); checksum `0x1cb24581` |

Capture alone, after placement (logs `build/tmp_fork/cap/a_def.log`,
`a_p5.log`, `a_p12.log`; the `c_*.log` files are the same three runs with the
A+B binary and have identical numbers):

| | no option / =5 | =12 |
|---|---:|---:|
| iterations | 17 | 24 |
| best legal wirelength (at) | 185898 (12) | 185898 (12) |
| `clk_px` | 149.12 MHz | 151.49 |
| `clk_sys` | 154.61 | 155.26 |
| `clk_rd` | 137.21 | 148.99 |
| `tclk_g` | 469.70 | 469.70 |
| HeAP time on the VM | 101–109 s unloaded | 127–136 s |

In this design the 7 extra iterations found nothing better; the Fmax
differences come from the refinement starting from another random state.

Commands: `build/tmp_fork/scripts/cap.sh <binary> <tag> [options]`
(`--json build/cap_cut/area/final_cap_modea_top/flat.json --device
xc7z020clg400-1 --seed 1 -o xdc=constraints/pynq_z1_hdmi.xdc --freq 100
--no-route`), and for the carry test
`OUT=build/tmp_fork/ctA_def NEXTPNR_HIMBAECHEL_BIN=<binary>
rtl/h264/eval/carry_test/run.sh` (with `NEXTPNR_ARGS="-o carry-trim=on"` for
the second).

Not tested: the core and the combined design (host only).

**Task A is ready to release as it is** (see "Release procedure"). A host
package is waiting for it.

## Task B: what was found

### The mechanism (from the source, confirmed on a small design)

`StrictLegaliser` in `placer_heap.cc`:

- It unbinds all movable cells and legalises them from a priority queue,
  largest `chain_size × weight` first, whatever their region.
- A cluster (carry chain) is placed by `try_place_cluster`. It may take the
  site of a single cell, but never of a cell of another cluster:
  `bound->cluster != ClusterId() && (!p->cfg.chainRipup || radius <
  chain_ripup_radius)` and `chainRipup` is false for xilinx (set in
  `PlacerHeapCfg::PlacerHeapCfg`, never changed). **The brief said "only as a
  last resort": in fact never.**
- A region-constrained cell only looks at tiles of its region
  (`pick_random_loc_for_cell` clamps the box; `testRegion` on every target).
- So when larger unconstrained chains are legalised first and take the carry
  columns of the rectangle, a constrained chain has no legal place, and it
  searches until `cell_placement_timeout` = cells²/8 attempts (656,614,441 for
  the combined design: 18–25 min).

**Carry chains use only half the CARRY4 bels.** `pack_carry.cc` gives the
chain cells `constr_abs_z` with slice 0 of the tile (`constr_z = BEL_CARRY4`,
LUTs at `z << 4`), and one row is skipped every 25 CARRY4. So a chain can only
sit in the first slice of a CLB tile: the device has 13,300 CARRY4 bels but
6,650 chain sites, and the rectangle X128..183 Y0..103 has about 1,700, not
3,400. The combined design has 3,436 CARRY4 (2,791 core, 645 constrained):
52 % of the device's chain sites, not the 25 % the utilisation line prints. In
the reproduction "64 of 128 CARRY4 sites free" still left no place for a
2-CARRY4 chain: the free ones are the second slices.

Not verified on the combined design itself (it cannot be placed on the VM):
that the unconstrained core chains are what filled the rectangle there. The
new error report would say so.

### The reproduction (fails with the same error on `95024cd`)

Files in `build/tmp_fork/repro/` (not in git; `region_repro.v` and
`region_repro.xdc` are small and worth keeping):

- `region_repro.v`: instance `u` = 150 counters of 96 bits (unconstrained,
  24 CARRY4 each), instance `a` = 4 counters of 8 bits (2 CARRY4 each).
  Pins: clk H16, led R14/P14, btn D19/D20.
- Synthesis (33 s): `yosys -p "read_verilog region_repro.v; synth_xilinx
  -flatten -abc9 -arch xc7 -top region_repro; write_json top.json"`
  (3,608 CARRY4, 14,588 FF).
- Placement: `scripts/repro.sh <binary> <tag>` = `--seed 1 --freq 100
  --placer-heap-beta 0.95 -o region=a.:128,5,133,20 --no-route`. The rectangle
  is inside the columns that `u`'s chains fill completely without a region
  (`old_noreg.log`, 81 s HeAP).

| binary | result | log |
|---|---|---|
| `95024cd` (installed) | `ERROR: Unable to find legal placement for cell '…PACKED_CARRY4$' of type 'CARRY4' after 134799991 attempts`, first iteration, 161 s | `old_reg.log` |
| WIP without the ordering (`build/tmp_fork/nofix/`, sha256 `77372e56…`, an earlier form of the report) | fails in 8 s: "128 CARRY4 sites: 64 free, 0 occupied by cells of this region, …, 64 by unconstrained cells" | `nofix_reg.log` |
| WIP `a8b6258b` (`build/tmp_fork/new/`, sha256 `f8145bcb…`) | places, 54 s; 30 iterations, best at 25; log: "82 cells inside X128..133 Y5..20, 7 outside (0 of them constrained)"; `region_check.py new_reg.pkl new_reg.labels 128,5,133,20`: 82 inside, 0 outside; Fmax 150.31 MHz, checksum `0xcea2f1bb` | `new_reg.log` |
| WIP, region too small (`scripts/repro_small.sh`, `a.:128,5,128,9`) | fails in 7 s with the report (below) | `new_small.log` |

The report of the last run: `Unable to find legal placement for cell '…' of
type 'CARRY4' in its region '$SOFT_REGION0[a.]' (X128..128 Y5..9) after 177745
attempts. Its cluster has 18 cells, 2 of them CARRY4; 4 CARRY4 cells of the
region are not placed yet. The region has 10 CARRY4 sites: 6 free, 4 occupied
by cells of this region, 0 by cells of another region, 0 by unconstrained
cells, 0 by fixed cells. The whole cluster fits inside the region from 8 of
them, and at 0 of those all its bels are free (…)`.

## Task B: what is implemented (`a8b6258b`)

All in `StrictLegaliser` (`common/place/placer_heap.cc`), plus one line in
`himbaechel/uarch/xilinx/soft_regions.cc`. "Constrained" = the cell has a
`Region` with `constr_bels` (`in_a_region`). Without such cells nothing
changes.

- `legalise_priority(cell)`: the queue priority, used at all four
  `remaining.emplace` places. Constrained cells get `+ (1 << 28)`, so they are
  all legalised before any unconstrained cell, in the old order among
  themselves.
- `keeps_its_place(bound, wants)`: an unconstrained cell never takes the site
  of a constrained one (checked in `try_place_cell` and `try_place_cluster`).
  Together: the constrained cells are legalised as if the unconstrained ones
  were not there, and are never moved afterwards by them.
- `region_attempt_limit(ci)`: a constrained cell's search stops after
  `5 × (max(max_x, max_y) + 2)² + 64 × max(tiles of the region with bels for
  it, 16)` attempts (about 180,000 in the reproduction: seconds).
- `region_placement_failed(ci)`: the error above. Region name and rectangle,
  cell type, cluster size, cells of the type still unplaced, sites of the type
  in the region (free, occupied by this region's cells, by another region's,
  by unconstrained cells, by fixed cells), and from how many sites the whole
  cluster fits inside the region and at how many of those all its bels are
  free.
- `soft_regions.cc`: the region is named `$SOFT_REGION<i>[<prefix>]` instead
  of `$SOFT_REGION<i>`, so the message names the prefix. The name is not used
  elsewhere.
- **Not implemented:** letting a constrained chain rip up unconstrained
  chains. With the ordering no unconstrained movable cell is bound while the
  constrained ones are legalised, so it would never be used.

Known weakness of the report: "fits from N sites" counts roots in both slices
of a tile, because `getClusterPlacement` accepts a root CARRY4 in the second
slice (the placement is then invalid). The "all its bels are free" number is
the useful one.

### Task B checks

| check | status |
|---|---|
| reproduction fails before, places after | PASSED (table above) |
| `region_check.py`: constrained cells inside | PASSED on the reproduction (82 inside, 0 outside) |
| a real failure is fast and names region, type, free/occupied sites | PASSED (7–8 s) |
| a run without regions is bit-identical | PASSED on capture alone: checksum `0xb339144c` (`build/tmp_fork/cap/c_def.log`, binary `f8145bcb…`). NOT RUN on the carry test with this binary |
| carry test frames identical to `95024cd`, without options and with `-o carry-trim=on` | NOT RUN for `a8b6258b` (passed for `22b08df7` only) |
| A2 capture-alone region run (`-o region=b.:128,0,183,103`) still places, constrained cells inside, Fmax no worse than 07-results (region column: `clk_px` 183.99, `clk_sys` 141.94, `clk_rd` 132.87, `tclk_g` 529.66) | NOT RUN |
| combined design (cp14d) | NOT RUN: host only |

About the A2 run: nearly all movable cells of that design are constrained, so
their order is unchanged, but the few unconstrained movable cells now come
last, which shifts the random sequence. Expect a different placement, not a
bit-identical one; "no worse" is then partly luck. The old run took 584 s of
HeAP on an unloaded VM.

## What to do next, in order

1. **Release task A** (it passed everything): cherry-pick `22b08df7` onto
   `carry-di-bypass` with a final message (drop "WIP"), rebuild, check the
   binary's sha256 against `d69880a7…` or rerun the two carry tests, then the
   release procedure below. Tell the coordinator the commit hash, the option
   name and the binary path.
2. Task B: build `a8b6258b` (or reuse `build/tmp_fork/new/nextpnr-himbaechel`,
   sha256 `f8145bcb…`, built from exactly that tree) and run the two carry
   tests (`cmp` against `build/tmp_a23/ct_a3_def/top.frames` and
   `ct_a3_trim/top.frames`).
3. A2 region run: `scripts/cap.sh build/tmp_fork/new/nextpnr-himbaechel c_reg
   -o region=b.:128,0,183,103 -o region-labels=build/tmp_fork/cap/c_reg.labels`,
   then `pnr_index.py c_reg.json c_reg.pkl` and `region_check.py c_reg.pkl
   c_reg.labels 128,0,183,103`. Compare Fmax with the figures above.
4. Release task B as a second commit; add the reproduction recipe to
   `vendor/nextpnr.md`.
5. On the host: rerun a cp14d job. If it still fails, it now fails in seconds
   and the report says who holds the chain sites.
6. Report to the user for `docs/phases/07-results.md` (do not edit it or the
   closure plan): the numbers above, the "half the CARRY4 bels" finding, and
   that the 0.8 rule never ended a run.

## Building and test binaries

- `source pynq/env.sh`. Incremental build:
  `cd pynq/src/nextpnr/build && make -j1 nextpnr-himbaechel` (about 2.5 min of
  CPU for `placer_heap.cc` + `xilinx.cc` + the LTO link).
- **Set `TMPDIR=$PWD/build/tmp_fork/tmp`** for the build: the link writes LTO
  files to `/tmp`, a 1 GB tmpfs that is nearly full. A failed link there
  ("lto1: fatal error: write: No space left on device") deletes
  `build/nextpnr-himbaechel` and leaves `/tmp/cc*.ltrans*.o` behind.
- `pynq/src/nextpnr/build/` now holds objects of the `22b08df7` tree, while the
  checkout is `95024cd`: the next `make` recompiles what differs.
- A test binary must be called `nextpnr-himbaechel` (so `pgrep -x
  nextpnr-himbaec` sees it): copy it to its own directory, e.g.
  `build/tmp_fork/<name>/nextpnr-himbaechel`, and select it with
  `NEXTPNR_HIMBAECHEL_BIN=<path>` (the `nextpnr-xilinx` shim honours it) or
  call it directly.
- The binary still prints "Version 12b4fb4" (from the cmake configure step).

## Release procedure

- One commit per topic on `carry-di-bypass`, authored as meatbag-18a
  (`145869052+meatbag-18a@users.noreply.github.com`: it is the submodule's
  local git config; check `git -C pynq/src/nextpnr config user.email`). Never
  rewrite commits, never force-push, never rename or delete branches.
- Push only the fork branch: `git -C pynq/src/nextpnr push origin
  carry-di-bypass` (plain fast-forward). Do not push the main repo.
- Install by hand as "Installed binary" in `vendor/nextpnr.md` describes: keep
  the current one as `pynq/opt/bin/nextpnr-himbaechel.95024cd`, copy the new
  build over `pynq/opt/bin/nextpnr-himbaechel`, record both sha256.
- Main repo, on `master`, by explicit path only (`git status --short <file>`
  first; other sessions have uncommitted work): the submodule pin
  `pynq/src/nextpnr`, `NEXTPNR_FORK_HASH` in `pynq/install.sh` (line 35), and
  `vendor/nextpnr.md` (an entry per commit in the style of the existing ones,
  the "Status" pin line and the "Installed binary" list).

## VM rules

- 2 vCPUs, 5.8 GB RAM, shared with other agents that have priority.
- Every compile and every nextpnr run: `nice -n 19`, under
  `flock build/todo_heavy.lock`, and only with ≥ 1.2 GB available in
  `free -m`. `build/tmp_fork/scripts/heavy.sh <cmd…>` does all three and waits.
- One nextpnr at a time: `pgrep -x nextpnr-himbaec`.
- No run over about 20 min. Never place the core or the combined design here.
- Scratch under `build/tmp_fork/`; delete placed JSONs after indexing them
  (23–34 MB each). Do not touch `build/handoff/*` (read only) or `build/wt_*`.

## Pitfalls met

- The lock queue is long and not first-come-first-served: a 3-minute build
  waited 15–20 min, and one carry test took 39 min of wall time.
- `/usr/bin/time` is not installed; use `$SECONDS`.
- `pgrep -f "<text>"` in a wait loop matches the shell that runs the loop.
- `rtl/h264/eval/carry_test/run.sh` refuses to start while another nextpnr
  runs and takes about 1.1 GB in the router.
- The exact capture-alone command is not written down anywhere else; the one
  in `scripts/cap.sh` reproduces the checksum of `build/tmp_a23/cap/base.log`.
- `region_check.py` needs a `.pkl` from `pnr_index.py <placed.json> <pkl>` and
  the file from `-o region-labels=`.

## Continuation, 2026-12-13 (second agent)

- **Task A released**: `dd7d580e` on `carry-di-bypass` (tree `2e7fcb86`,
  identical to `22b08df7`'s), pushed. Rebuilt from the checkout: sha256
  `d69880a7…`, bit-identical to the tested binary. Installed as
  `pynq/opt/bin/nextpnr-himbaechel`; the previous one is
  `pynq/opt/bin/nextpnr-himbaechel.95024cd`. Pin, `NEXTPNR_FORK_HASH` and
  `vendor/nextpnr.md` updated in the main repo. Coordinator told.
- Both binaries print "Version 1.0.0-519-g68242b51", not "12b4fb4".
- `build/tmp_fork/new/nextpnr-himbaechel` (`f8145bcb…`): its sources
  (`scratchpad/*.final`) were compared with `a8b6258b` and are identical.
- Region carry capacity (prjxray tilegrid): X128..183 Y0..103 holds 1,700
  CLB tiles (17 columns × 100 rows) = 1,700 chain sites; device 6,650.
  Capture alone's `b.` cells: 657 CARRY4 in 290 chains (117 of 1, 112 of
  2, longest 12), from `build/tmp_a23/cap/reg.json`: 39 % of the sites.
- Task B checks running: `build/tmp_fork/scripts/checkB.sh` (log
  `build/tmp_fork/checkB.log`): carry tests into `build/tmp_fork/ctB_def`,
  `ctB_trim`, then `cap.sh … c_reg` with the region.
- Carry tests with the region binary (`f8145bcb…`): both PASSED (frames
  identical to `build/tmp_a23/ct_a3_{def,trim}`; 142 s and 359 s).
- **Task C (coordinator, 2026-12-13): a reloaded placement loses the
  derived clocks.** `pack()` reads the XDC and runs
  `generate_constraints()`; `--no-pack` skips both and the JSON has no
  clock constraints, so every clock is timed at `--freq` (host package
  cp15a, E50 log). WIP fix `d9863334` on the local branch
  `wip/reload-clocks` (on top of `a8b6258b`):
  `XilinxImpl::ensure_clock_constraints()` (pack.cc), called first in
  `prePlace()` and `preRoute()`, does nothing after `pack()`; otherwise it
  rereads only the `create_clock` lines (`parse_xdc(f, true)`) and runs
  `XC7Packer::generate_constraints()`. Binary: `build/tmp_fork/clk/`
  (build log `clk_build.log`); checks: `scripts/checkC.sh` (capture alone
  full flow `k_def`, checksum must be `0xb339144c`; reload-and-route
  `k_rel`, its derived lines and per-clock targets must match `k_def`).
- A2 capture-alone region run with the region binary (`f8145bcb…`,
  `build/tmp_fork/cap/c_reg.log`): places; 12 HeAP iterations (best
  277,119 at 7; the old run: 18, best 250,488 at 13), HeAP 295 s (old
  584 s), 699 s wall; `region_check.py`: 14,537 constrained inside, 0
  outside. After placement against 07-results' region column: `clk_px`
  152.88 (183.99), `clk_sys` 150.58 (141.94), `clk_rd` 128.73 (132.87),
  `tclk_g` 313.19 (529.66); all PASS. Different placement, as expected.
- **Plan changed by the coordinator (user):** both fixes on
  `carry-di-bypass`, ONE binary (`build/tmp_fork/clk/`, built from
  `d9863334`'s tree), tested once by `scripts/checkD.sh`: (a) carry test =
  `ctA_def` frames; (b) `k_def` placement + `k_rel` reload must show the
  same derived lines and per-clock targets; (c) `k_reg` region run, all
  constrained inside. Then push, install, pin, two entries.
- Local commits on `carry-di-bypass` (NOT pushed until checkD passes):
  `46c629ab` region (tree = `a8b6258b`'s), `4af8fe51` reload clocks (tree
  = `d9863334`'s = the `build/tmp_fork/clk` binary, sha256 `185b672e…`).
  checkD running, log `build/tmp_fork/checkD.log`.
- **checkD PASSED** (`build/tmp_fork/checkD.log`): (a) carry test frames
  identical to `ctA_def` (270 s); (b) `k_def` checksum `0xb339144c`, reload
  `k_rel` routed in 31 s, 15 derived/input-frequency lines identical, targets
  148.5/148.5/125/100 identical; (c) `k_reg` checksum `0x537cc0e6` (= the
  region-only `c_reg`), 14,537 inside, 0 outside.
- **Released**: `46c629ab` + `4af8fe51` pushed on `carry-di-bypass`;
  installed `185b672e…` as `pynq/opt/bin/nextpnr-himbaechel`, previous kept
  as `.dd7d580`; pin, `NEXTPNR_FORK_HASH`, two `vendor/nextpnr.md` entries.
  Local WIP branches `wip/patience-region`, `wip/reload-clocks` left as is.
  Still to do: report (07-results is the user's; not edited).
