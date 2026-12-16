# Brief: upstream PR for HeAP's control-set dead end (for a parallel-nextpnr session)

**Trigger (orchestrator):** the first time `rtl/top/bitstream.sh` writes a mode A bitstream, ask the user
for approval to start this (user, 2026-12-15). Only after an explicit yes, send this brief to one of
parallel-nextpnr's sessions (`ListAgents`; e.g. "nextpnr routing performance optimization"), one agent.
Do not start it earlier: it competes for the dev VM with the critical path.

---

You are working in `~/projects/parallel-nextpnr` (read its `AGENTS.md` and `docs/perf/UPSTREAM-PRS.md`
first; follow that repository's conventions). The fpga-video-mirror project found a legaliser dead end
in its nextpnr fork, and the same code pattern is in upstream (openXC7 nextpnr `main`, `upstream/main` =
`1f7a9872` when this was written). Deliver an upstream-targeted fix branch and a draft PR text.

## What is known (fork side)
- Symptom (fork, xc7z020, soft regions + `-o lut-density`): HeAP's strict legaliser aborts with
  "Unable to find legal placement for cell … SLICE_FFX in its region …" although thousands of FF sites
  of the region are free (cp26: 14,660 of 24,000; cp27: 7,243 of 10,192).
- Diagnosis (fork commit `dff9987d` on branch `region-legalise-fallback` in
  `~/projects/fpga-video-mirror/pynq/src/nextpnr`): `try_place_cell` tests a flip-flop's control set
  (`test_ctrl_set`) *before* any rip-up, so a control-set group (half slice) holding another set is
  never cleared. When every group in the cell's search area holds some other set, none of the free FF
  bels is legal and the search ends at the attempt limit.
- Fork fix `87b44d4c` (same branch; 384 lines in `common/place/placer_heap.cc`): `evict_for` (clear the
  group needing the fewest moves, preferring moves whose FFs all join a group of their own set),
  `place_outside_region` (soft regions only), density-limit handling, diagnostics. Write-up in
  `~/projects/fpga-video-mirror/vendor/nextpnr.md`, section `region-legalise-fallback`.
- Reproduction (fork features): `~/projects/fpga-video-mirror/build/nextpnr-cp28/repro/`
  (two overlapping regions, many CE/SR sets, `-o lut-density=0.72`).

## What upstream has (orchestrator's reading, not reproduced)
`upstream/main:common/place/placer_heap.cc`: `try_place_cell` (~line 1481) skips bels where
`!p->test_ctrl_set(sz, ci->name)` before the rip-up branch; the generic error at ~1355 ("Unable to find
legal placement for cell … after %d attempts"). Upstream supports hard regions through
`createRectangularRegion` / `constrainCellToRegion` (Python, `common/kernel/basectx.cc`), and
`pick_random_loc_for_cell` clamps the search to the region. Expected trigger upstream: a region (or a
nearly full device) whose control-set groups are all claimed by other sets.

## Deliverables
1. **Reproduce on plain upstream** (`upstream/main`, no fork features): a small xc7 design with many
   FF control sets (CE/SR) and a Python pre-place script constraining part of it to a rectangle, or a
   near-full device, that fails with the upstream error. If it does not reproduce, stop and report why
   (that is a valid outcome: then upstream is not affected in practice).
2. **Root-cause analysis** on upstream with evidence (instrumentation or a trace), not by analogy.
3. **Fix branch** on `upstream/main` in this repository's naming scheme (e.g. `fix/heap-ctrlset-evict`),
   one commit, minimal: only the generic eviction; **no** soft-region fallback (upstream regions are
   hard), **no** density-limit code, no fork diagnostics. Behaviour must be unchanged for designs that
   legalise today: show it on this repository's usual benches (`docs/perf/UPSTREAM-PRS.md`
   "Verification") and on the reproduction.
4. **A proper PR draft for the `region-legalise-fallback` fix** (user, 2026-12-15): the branch above is
   the upstream-ready form of fork commit `87b44d4c`, and its PR message is written in full, ready to paste
   (title, summary, the problem with the reproduction, root cause, the fix, what was left out of the fork
   version and why, test/bench results, behaviour change for designs that place today). Add it as entry
   14 in `docs/perf/UPSTREAM-PRS.md` (same format as 1–13, with the conflict-matrix row against the other
   13 branches) and also as a standalone file next to it (e.g. `docs/perf/pr-14-heap-ctrlset-evict.md`).
5. Do **not** push and do not open a PR: report back; the user decides about pushing.

## Rules
The dev VM is shared and has OOM-crashed: one heavy process at a time under the project's heavy lock,
MemAvailable checked first, no chipdb regeneration or pypy runs, scratch under `build/`. Commit as the
repository's configured identity. Never force-push, rename or delete branches. Report: repro result,
cause with evidence, branch and commit, bench comparison, the PR text's location.
