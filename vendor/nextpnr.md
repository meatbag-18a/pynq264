# nextpnr (openXC7 himbaechel xilinx): submodule `pynq/src/nextpnr`

`pynq/src/nextpnr` is a git submodule: the project's fork
https://github.com/meatbag-18a/nextpnr of https://github.com/openXC7/nextpnr,
with the full upstream history. Our changes are commits on the branch
**`carry-di-bypass`** of the fork. This repository pins a commit of that
branch, and `pynq/install.sh` builds it like any other pin.

- Base: openXC7 `12b4fb47e13de471fe434ef957baebbf2c090545` (merge of
  openXC7/nextpnr#288, 2026-12-05), the commit that toolchain-installer pins
  as `NEXTPNR_HASH` and that the prjxray-db pin (`6ce4c9c`) belongs to.
- `pynq/install.sh` checks `NEXTPNR_FORK_BASE` (the base above) against
  toolchain-installer's `NEXTPNR_HASH`, and the submodule pin against
  `NEXTPNR_FORK_HASH`. To move to a newer openXC7 nextpnr: rebase the branch
  onto it (as a new branch: never rewrite a pushed branch), then update both
  variables and the pin.

In the submodule checkout: remote `origin` = the fork (fetch over HTTPS,
push over SSH), `upstream` = openXC7/nextpnr. Commits made there are
attributed to meatbag-18a, set in the submodule's local git config.

## Commits on `carry-di-bypass`

- `f29e8ae` xilinx: feed carry DI from the slice bypass pin, not a 5LUT
  feed-through (T2, docs/phases/06b-results.md step 8).
  - `pack_carry.cc`: a carry DI that is not driven by a single-load LUT
    able to share its position is left on its net. The router brings it
    in on the slice bypass pin [A-D]X: the AX leg of the [A-D]CY0 mux,
    which is the bit-clear default (prjxray's `CARRY4.ACY0` selects O5).
    Before, every such DI got a LUT1 feed-through in the 5LUT. The S LUT
    may now be a LUT6, moved into the carry position or duplicated there.
    The chain root's position A keeps a LUT on DI unless it is the CYINIT
    net, because CYINIT holds AX there.
  - `xilinx.cc` (`assign_cell_tags`): a bypassed DI is recorded in the
    carry's `x_sigs`. The slice validity check uses those to keep the
    flip-flop D bypass and the F7/F8 selects off a claimed pin.
  - No FASM change was needed.

- `d66e1c5` xilinx: `-o carry-di-bypass=fit|always`. The commit message
  still says "carry tests not yet run" (pushed as is, not rewritten); they
  were run before pushing (2026-12-11, closure plan step 4):
  - `always` (default) is f29e8ae's behaviour; `fit` takes the bypass only
    where the 5LUT cannot hold DI.
  - `rtl/h264/eval/carry_test/run.sh`, default: 412 DIs on the bypass
    (AX-DX), 16 on O5; `check_carry_di.py` OK; bit2fasm round trip
    identical (carry mux features and whole frames).
  - Same with `-o carry-di-bypass=fit`: every DI fits its 5LUT, so all
    428 routed via O5; `check_carry_di.py` OK; round trip identical.
  - No hardware check of `fit` (needed only if `fit` is ever used).
- `dce200b` xilinx: count LUT positions, not LUT cells (T1).
  - `part_resources.cc`: a SLICE_LUTX cell takes a whole position (6LUT +
    5LUT bel) when it uses A6 or both outputs, or is an SRLC32E; every
    other cell can pair. Lower bound on positions: whole + ceil(pairable /
    2). `check_part_limits` refuses on that bound, for every part (an
    xc7z020 has the whole die, so before there was no LUT check at all:
    the 87 % / >100 % figures were the utilisation line only).
  - Log lines: after packing (also `--pack-only`), just above the device
    utilisation, `LUT positions: N SLICE_LUTX cells need at least M of
    53200 positions`; after placement, the positions actually occupied.
  - The utilisation table itself still divides cells by 6LUT bels.
  - Checked: the carry test design routes, `check_carry_di.py` OK, bit2fasm
    round trip identical, and its frames are identical to `d66e1c5`'s.

- `9935c3f` xilinx: `-o carry-trim=on` (off by default) drops the carry
  positions above the last one whose O or CO is read (docs/phases/07-results.md,
  "Carry chains").
  - `pack_carry.cc`: yosys pads every `$alu` to a whole CARRY4 (S = 0, DI = 0
    above the result); each such position took a LUT position for a GND
    feed-through on S. With the option the dead MUXCY/XORCYs are removed before
    the CARRY4s are formed: the CARRY4 keeps its bel, the dropped positions'
    S/DI pins stay unconnected and their 6LUT/5LUT are free for other logic.
    LUTs that fed only dropped pins are removed too. No FASM change.
  - `rtl/h264/eval/carry_test/run.sh` with `NEXTPNR_ARGS="-o carry-trim=on"`
    (test design with the new `nar` unit: six 5-bit adders, 3 dead positions
    each): 19 positions dropped, 21 of the 22 unconnected positions hold
    other logic in their LUTs after placement (`rtl/h264/eval/carry/freed_luts.py`);
    `check_carry_di.py` OK; bit2fasm round trip identical.
  - **Hardware check passed** (2026-12-11, user, on the PYNQ-Z1):
    `build/carry/carry_test_trim/carry_test_top.bit`. Self-checks clean (LD1 on,
    LD2 off); the injected error (BTN0) is caught; BTN1 clears it. The option
    stays off by default in the fork. The mode A P&R packages pass
    `-o carry-trim=on` explicitly.

- `878a25e` xilinx: build the delay matrix in `preRoute` for a reloaded
  placement (closure plan step A1, docs/prompts/closure-plan-mode-a.md).
  - `xilinx.cc`: the `-o delay-matrix` handling moves from `prePlace()` into
    `ensure_delay_matrix()`, called from `prePlace()` and `preRoute()`; it
    runs once per process (`dm_attempted`). Before, a run with
    `--no-pack --no-place` never built the table, so router2's A* ran on
    the tuned formula (run 4 core: 98,726 overused wires after iteration 1
    instead of the full flow's 72,014).
  - The full flow is unchanged: the table is built once, in `prePlace()`.

- `68242b5` xilinx: recognise a carry DI's own 5LUT by placement on a
  reloaded design.
  - `xilinx.cc` (`assign_cell_tags`): since `f29e8ae` the own-5LUT test used
    the packer's cluster and `constr_*`, which a reloaded `placed.json` does
    not have. Every DI then looked bypassed, and a chain root with a 5LUT
    on DI0 stopped with "needs the bypass pin that CYINIT net ... holds":
    no fork binary could reload a placement. The 5LUT bel in the same
    position of the CARRY4's slice now counts too.
  - Checks, both commits (2026-12-12, `rtl/h264/eval/carry_test/run.sh`):
    - default and `NEXTPNR_ARGS="-o carry-trim=on"`: `check_carry_di.py` OK,
      bit2fasm round trip identical; with carry-trim, `top.frames` is
      identical to the hardware-checked `9935c3f` build
      (`build/carry/carry_test_trim/`), so the full flow is unchanged.
    - reload of the carry test placement (carry-trim): routes, 0 overuse;
      `check_carry_di.py` output identical to the full flow's. Overused
      wires after iteration 1: 2,687, against 2,666 in the full flow and
      3,091 with `-o delay-matrix=off` (the old reload behaviour). The
      table itself is the same (it depends on the chipdb only); the
      remaining 0.8 % was not traced (the routed result differs too).
    - the combined design's and the core's placements
      (`build/handoff/cp14r`, `cp12r`) load and reach router setup on the
      VM. Their iteration-1 figures are the host's job: packages `cp14r`
      and `cp12r` (`rtl/h264/eval/handoff/make_cp14r.sh`).

- `0a56d91` xilinx: `-o region=<prefix>:x0,y0,x1,y1`, soft placement regions
  (closure plan step A2).
  - **Syntax.** `-o region=<name prefix>:x0,y0,x1,y1`, repeatable. The
    rectangle is in the chipdb tile grid, inclusive: the `X<x>Y<y>` of bel
    names, which is prjxray's `grid_x`/`grid_y` (y grows downward).
    `-o region=<name prefix>:none` exempts a sub-hierarchy. Where several
    prefixes match, the longest wins. Example:
    `-o region=b.:128,0,183,103 -o region=b.aud.cap.:none`.
    `-o region-labels=<file>` writes `<cell>\t<prefix or ->\t<constrained 0/1>`
    for every cell.
  - **Effect.** The CLB, BRAM and DSP cells of the prefix get nextpnr's
    `Region` constraint (HeAP, its legaliser and the refinement honour it).
    Nothing is exclusive, unlike `-o pr-window`: other cells may be placed in
    the rectangle and any net may route through.
  - **Matching** (`soft_regions.cc`, on the packed netlist, before
    placement; the model is `rtl/h264/eval/congestion/hier_labels.py`): a
    cell takes the label of its own name, else of a net it drives (name or
    alias), else the majority label of the cells it shares a net of at most
    64 pins with, repeated to a fixed point. A hierarchical name that
    matches no prefix is a label of its own, so the rest of the design
    votes too. A cluster (carry chain, LUT-RAM group) takes the majority of
    its members.
  - **Not constrained:** cells that already have a bel (I/O, SERDES, MMCM,
    BUFG, PS7, LOC) or share a cluster with one; bel types outside
    CLB/BRAM/DSP tiles (pads); all cells of a type the rectangle has too
    few bels for (a warning).
  - **Log:** cells labelled and how; per region the cells constrained by
    type and the LUT positions they need against the rectangle's; after
    placement, cells inside and outside and the positions occupied.
  - Checks (2026-12-12; numbers in docs/phases/07-results.md, "A2/A3"):
    - combined CP14 netlist: 72,441 of 72,477 cells labelled; against the
      reference labelling 14,481 cells agree on `b.`, 11 differ, and the
      fork's `b.` cells hold 6,502 LUT positions of CP14's placement against
      the reference's 6,504 (`region_check.py`);
    - capture alone (`cap_modea_top`) with `-o region=b.:128,0,183,103`:
      all 14,537 constrained cells inside the rectangle;
    - carry test design without `-o region`: frames identical to `68242b5`,
      and with `-o carry-trim=on` identical to the hardware-checked
      `9935c3f` build; `check_carry_di.py` OK, bit2fasm round trip identical.

- `95024cd` xilinx: `-o lut-density=F`, a per-tile LUT density target for
  HeAP's spreader (closure plan step A3).
  - **Why.** The spreader counts LUT cells against LUT bels, two per
    position (6LUT and 5LUT), but most LUT cells block the other bel of
    their position. A tile counted as over-full only above 16 cells, and an
    over-full region grew until beta of its bels sufficed. So
    `--placer-heap-beta` 0.45–0.5 allowed 90–100 % of the positions.
  - **Syntax.** `-o lut-density=F`, F from 0.3 to 1: the fraction of the
    LUT positions of every CLB tile the spreader fills (F × 8 positions).
    Absent: nothing changes. `--placer-heap-beta` still applies to the
    other cell types.
  - **How.** `placer_heap`: `PlacerHeapCfg::get_spread_capacity(ctx,
    bucket)` gives the share of a bucket's bels in a tile that may be
    filled, asked before every spreading pass. The tile capacity is that
    share (rounded per tile in a fixed dither pattern, so the mean holds)
    less the cells fixed there for the pass (carry-chain LUTs move with
    their CARRY4). It serves both to find over-full tiles and to grow their
    regions. `xilinx.cc` turns positions into cells with the LUT cells per
    position of the last legal placement (before the first: an estimate),
    and logs it every iteration (`lut-density 0.70: 1.224 LUT cells per
    position ...`). A design that needs more than 97 % of the target gets
    the target raised, with a warning.
  - **It is a target for the spreader, not a limit.** The legaliser and the
    refinement place where they like, and carry chains keep their shape:
    some bins stay above it.
  - Checks (2026-12-12, small designs only; docs/phases/07-results.md,
    "A2/A3"):
    - capture alone in its region, 8×8-tile bins at least 25 % full:
      without the option median 91 %, 27 of 54 bins above 90 %; with
      `-o lut-density=0.70` median 65 %, mean 67 %, 4 of 68 bins above 90 %
      and 16 above 80 %. The refinement does not undo the spreading;
    - carry test design without the option: frames identical to `68242b5`,
      and with `-o carry-trim=on` identical to the hardware-checked
      `9935c3f` build; `check_carry_di.py` OK, bit2fasm round trip
      identical.
    - **Pending on the host:** the H.264 core alone (package `cp12d`) and
      the combined design (`cp14d`), `rtl/h264/eval/handoff/make_cp14d.sh`.
      A core placement at 0.72 on the VM was stopped after 13 HeAP
      iterations (40 min; with an earlier form of the capacity that did not
      subtract the fixed cells): its iterations took as long as without the
      option, and the legal wirelength was still falling (1.56M at
      iteration 13 against the 0.5 baseline's best of 1.76M), which is why
      HeAP ran on.

- `dd7d580` xilinx: `-o heap-patience=N`, HeAP's stall limit (closure
  plan; hand-over `docs/prompts/fork-patience-region-HANDOVER.md`).
  - **Why.** HeAP's main loop ends after 5 iterations in a row without a
    better legal placement (`stalled < 5`). On the host the same core
    netlist (package cp12d) stopped at iteration 10 (63–67 MHz after
    placement) or ran 28–29 (80–83 MHz): the stop rule's luck is worth
    ±15–20 % Fmax.
  - **Syntax.** `-o heap-patience=N`, an integer from 1 to 1000 (else an
    error). Absent or 5: nothing changes.
  - **Semantics.** N iterations in a row without a better legal wirelength
    end the loop. The placement with the least legal wirelength is kept as
    before, so a larger N never gives a worse legal wirelength; the Fmax
    after the refinement can still differ either way. The other loop
    condition (solved wirelength above 80 % of the legal one) still
    applies; it has never ended one of our runs (largest ratio seen 0.56,
    at iteration 28–29 of a core run), so with a large N it would end a
    core run near iteration 40–45 (an extrapolation).
  - **How.** `PlacerHeapCfg::patience` (default 5) replaces the constant;
    `XilinxImpl::configurePlacerHeap` sets it. The log names the value when
    it is not 5 and, after the loop, always prints `best legal placement:
    iteration #B of I, wirelen = W; stopped <why>`.
  - Checks (2026-12-13, binary sha256 `d69880a7…`; the rebuild from the
    commit's checkout is bit-identical to the tested binary):
    - carry test design without options: frames identical to `95024cd`,
      and with `-o carry-trim=on` identical as well; run.sh checks OK;
    - capture alone (`final_cap_modea_top`, `--freq 100`, seed 1,
      placement only): no option and `=5` give `95024cd`'s checksum
      `0xb339144c` (17 iterations, best legal 185,898 at 12); `=12` runs 24
      iterations and keeps the same best (185,898 at 12), checksum
      `0x1cb24581`; after placement `clk_px` 149.12 → 151.49, `clk_sys`
      154.61 → 155.26, `clk_rd` 137.21 → 148.99, `tclk_g` 469.70 both (the
      differences come from the refinement, not a better HeAP result);
      HeAP 101–109 s → 127–136 s on the VM.
    - **Pending on the host:** the H.264 core and the combined design.

## Status

- Pinned: `dd7d580` (submodule and `NEXTPNR_FORK_HASH`), pushed to the
  fork's `carry-di-bypass`. Its default behaviour in the full flow is
  `dce200b`'s (carry-trim, regions, the LUT density target and the HeAP
  patience are opt-in).
- T2 (`f29e8ae`) checked without hardware (`rtl/h264/eval/carry_test/`): the test design
  routes, the bypassed DIs use the AX-DX leg, every CARRY4 DI and S stays
  on its yosys net (`check_carry_di.py`), and the bitstream round-trips
  through bit2fasm to identical frames.
- **Hardware check passed** (2026-12-11, user, on the PYNQ-Z1): `carry_test_top.bit`
  built with the `f29e8ae` binary; all self-checks clean, injected error caught and
  cleared. See docs/phases/06b-results.md (step 8, T2).
- Effect on the H.264 core, `--pack-only`: 49,968 to 38,446 SLICE_LUTX cells,
  35,720 to 34,491 LUT sites (upper bound).
- T1 on the run 4 core netlist (`build/handoff/run4/inputs/top.json`),
  `--pack-only`: 34,936 SLICE_LUTX cells, at least 19,643 positions (36 %;
  4,349 whole, 30,587 pairable); `lut_sites.py` upper bound 32,388
  (60.9 %). The truth is between: run 2 placed ~32k.

## Installed binary

Installed by hand on 2026-12-13 (an incremental build of `dd7d580` in
`pynq/src/nextpnr/build`), without running `install.sh`:
- `pynq/opt/bin/nextpnr-himbaechel`: the fork at `dd7d580`, sha256
  `d69880a76c1555ec5088f96981559db8eb7e96b1a82937623accdb96d90612d8`. It
  still prints "Version 1.0.0-519-g68242b51": the version string comes from
  the cmake configure step, which predates the later fork commits.
- `pynq/opt/bin/nextpnr-himbaechel.95024cd`: the previous fork binary
  (`95024cd`), sha256
  `543a6bbe8cb56fab1dc73af3523e9368b654ca7e75201722d0c72d75433d02de`.
- `pynq/opt/bin/nextpnr-himbaechel.68242b5`: the previous fork binary
  (`68242b5`), sha256
  `34cf2769c00b584f1d04a7c5d65d076420d890b861c12b487571e4ce65b84e54`.
- `pynq/opt/bin/nextpnr-himbaechel.9935c3f`: the previous fork binary
  (`9935c3f`), sha256
  `4f2ea8510756874cdfdd56caddfb6a2fb5d548f9f16cbf6a70ecf7eb0e66d588`.
- `pynq/opt/bin/nextpnr-himbaechel.dce200b`: the previous fork binary
  (`dce200b`), sha256
  `cc4f93c5291f2d987c9c6ad063685bd741ed5987c05d0aee4e79fd0bf2366ac3`.
- `pynq/opt/bin/nextpnr-himbaechel.f29e8ae`: the previous fork binary
  (`f29e8ae`), sha256
  `b8e4f39edf751385556b0c2613b2df6d30f6431496afc5934e5d02c85e6f4d06`, kept
  for A/B.
- `pynq/opt/bin/nextpnr-himbaechel.orig`: the openXC7 `12b4fb4` binary,
  sha256
  `a982ec4a780a42e351a1e277c9e8a430835aff0dfcfe9c1581d4a5e09c394fd1` (the
  one in `build/h264/pnr_core/runs.txt`).
- Select one with `NEXTPNR_HIMBAECHEL_BIN=$PWD/pynq/opt/bin/<name>`
  (honoured by the `nextpnr-xilinx` shim).

The next normal `pynq/install.sh` rebuilds nextpnr from the pin and
installs over `nextpnr-himbaechel`; the `.orig`, `.f29e8ae`, `.dce200b`, `.9935c3f`, `.68242b5` and `.95024cd` files stay
until removed.
