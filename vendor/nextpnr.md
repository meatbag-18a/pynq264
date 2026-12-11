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

## Status

- Checked without hardware (`rtl/h264/eval/carry_test/`): the test design
  routes, the bypassed DIs use the AX-DX leg, every CARRY4 DI and S stays
  on its yosys net (`check_carry_di.py`), and the bitstream round-trips
  through bit2fasm to identical frames.
- **Hardware check pending**: `carry_test_top.bit` on the board, see
  docs/phases/06b-results.md (step 8, T2).
- Effect on the H.264 core, `--pack-only`: 49,968 to 38,446 SLICE_LUTX cells,
  35,720 to 34,491 LUT sites (upper bound).
