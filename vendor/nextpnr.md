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

### Unpushed WIP (local to this checkout, not pinned)

- `d66e1c5` xilinx: `-o carry-di-bypass=fit|always` (WIP checkpoint, carry
  tests not yet run). **Unpushed WIP**: it exists only in
  `pynq/src/nextpnr` on this machine. The submodule pin,
  `NEXTPNR_FORK_HASH` and the installed binary are all still `f29e8ae`.
  - `always` (default) is f29e8ae's behaviour.
  - `fit` takes the bypass only where the 5LUT cannot hold DI.
  - Built and pack-tested only (docs/phases/06b-results.md, "Run 3 cluster
    and congestion").
  - Before pushing and re-pinning: run `rtl/h264/eval/carry_test/run.sh`
    (`check_carry_di.py`, bit2fasm round trip) with the default and with
    `-o carry-di-bypass=fit`. A hardware check is needed only if `fit` is
    ever used.

## Status

- Checked without hardware (`rtl/h264/eval/carry_test/`): the test design
  routes, the bypassed DIs use the AX-DX leg, every CARRY4 DI and S stays
  on its yosys net (`check_carry_di.py`), and the bitstream round-trips
  through bit2fasm to identical frames.
- **Hardware check passed** (2026-12-11, user, on the PYNQ-Z1): `carry_test_top.bit`
  built with this binary; all self-checks clean, injected error caught and
  cleared. See docs/phases/06b-results.md (step 8, T2).
- Effect on the H.264 core, `--pack-only`: 49,968 to 38,446 SLICE_LUTX cells,
  35,720 to 34,491 LUT sites (upper bound).

## Installed binary

Installed by hand on 2026-12-11 (an incremental build of `f29e8ae` in
`pynq/src/nextpnr/build`), without running `install.sh`:
- `pynq/opt/bin/nextpnr-himbaechel`: the fork, sha256
  `b8e4f39edf751385556b0c2613b2df6d30f6431496afc5934e5d02c85e6f4d06`. It
  still prints "Version 12b4fb4": the version string comes from the cmake
  configure step, which predates the fork commit.
- `pynq/opt/bin/nextpnr-himbaechel.orig`: the openXC7 `12b4fb4` binary it
  replaced, sha256
  `a982ec4a780a42e351a1e277c9e8a430835aff0dfcfe9c1581d4a5e09c394fd1` (the
  one in `build/h264/pnr_core/runs.txt`). Select it with
  `NEXTPNR_HIMBAECHEL_BIN=$PWD/pynq/opt/bin/nextpnr-himbaechel.orig`
  (honoured by the `nextpnr-xilinx` shim).

The next normal `pynq/install.sh` rebuilds nextpnr from the pin (the pin
changed, so its build step is out of date) and installs over both
choices; the `.orig` file stays until removed.

