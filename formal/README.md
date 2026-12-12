# formal/: SymbiYosys proofs

Formal jobs, one directory per design under test, each with a `.sby` file.
The scheduler and arbiter proofs of the hardh264 rework (Phase 6b, "no
deadlock", `docs/phases/06b-hardh264-extensions.md`) go here.

Tools, all pinned in `pynq/`:
- **yosys** v0.71 and its `yosys-smtbmc`, from the pinned yosys build;
- **SymbiYosys** (`sby`), submodule `pynq/src/sby` at tag `v0.71` to match,
  installed into `pynq/opt` by `install.sh` (step `sby`);
- **z3** from Debian (`debs.txt`). Debian trixie has no yices2, so engines
  are written `smtbmc z3`.

## Running

```bash
source pynq/env.sh
formal/run.sh                     # every formal/*/*.sby, all tasks
formal/run.sh formal/toy/toy.sby  # one job
cd formal/toy && sby -f toy.sby prove   # one task, full log
```

`sby` exits 0 only if every task ends as expected. A task marked
`expect fail` (a deliberately broken variant) must fail, so the job also
checks that the assertions can catch the bug. Work directories
(`<job>_<task>/`, with `logfile.txt` and counterexample/cover traces as
`.vcd`) are git-ignored.

## Conventions
- Assertions sit in the RTL under `` `ifdef FORMAL `` (`read -formal`
  defines it). Start in reset with an `assume` in the first cycle.
- Prefer `mode prove` (k-induction): a basecase/induction pass is a proof for
  all reachable states, not just to the BMC depth. If induction fails on an
  unreachable state, add assertions that tie the state together rather than
  raising the depth.
- Add a `cover` task so vacuous proofs (assumptions that exclude everything)
  show up as unreachable covers.
- Where it is cheap, keep a broken variant (`` `define BROKEN `` or similar)
  as an `expect fail` task.
- Clocked assertions (`always @(posedge clk) assert ...`) are reported one
  step after the cycle they look at.

## Jobs

| Job | What | Result |
|---|---|---|
| `toy/toy.sby` | 2-requester round-robin arbiter (`rr_arb2.v`): grant ⊆ request, one-hot-or-zero, work conserving, no starvation under contention | `prove` passes by k-induction (depth 4); `cover` reaches alternating grants at step 4; `prove_broken` (fixed priority) fails the fairness assertion with a 4-step counterexample (steps 0–3) |

## Work in progress (not in `run.sh`)

### `s2_arb/`: S2 quantiser port arbiter (`rtl/h264/s2/s2_qarb.v`)

Stopped unfinished (user decision, 2026-12-11; TODO in PLAN.md). The job
file is `s2_arb/s2_arb.sby.wip`, so `run.sh` skips it; run it with
`cd formal/s2_arb && sby -f s2_arb.sby.wip <task>`.

- `s2_arb_fv.v`: the real `s2_qarb` driven by abstract requesters (AC
  block of 4 rows, luma DC 4-row and chroma DC 1-row Q/D transactions,
  coefficient-FIFO credit gating as in `s2_xform`) with fairness bounds
  (`K_RD`, `P_AC`, `G_DC`, at most 2 Q per DC unit between AC transaction
  ends). Asserts: one-hot-or-zero grant, grant starts only for a
  requester, grant held to the owner's done (against a shadow of the open
  transaction), writes/done only from the owner, bounded response for a
  continuously held `rq` (N_AC 9, N_L 11, N_CB 15, N_CR 16), helper
  invariants.
- What ran: task `prove` passed (basecase + k-induction, depth 18, 31 s,
  z3 < 45 MB). BMC to depth 20 with N_AC 8, N_L 10, N_CB 14 also passed,
  so those bounds are not tight (N_CR 15 was not finished).
- Not run: task `cover` (the handoff covers have never been checked, so
  vacuity is not excluded) and `prove_broken` (`S2_BROKEN_ARB`, expected
  to fail). Room (credit) recovery time is outside the liveness property.

### `s2_arb/equiv/`: s2_xform before vs after the s2_qarb extraction

`formal/s2_arb/equiv/run.sh [cut|full] [GOLD_REV] [GATE_REV]` compares
s2_xform at 38a1c62 (before) with 0e0a5e5 (after) using yosys
`equiv_make`/`equiv_simple`/`equiv_induct`; work goes to `build/formal/`.
- `cut` (default): the unchanged submodules are cut (nets into them
  compared, nets out of them shared). Proven: 427 of 427 `$equiv` cells,
  about 1 min.
- `full`: whole datapath flattened. Did not converge in ~30 min on the
  shared 2-vCPU VM (killed during `equiv_simple`); TODO: re-run on a quiet
  machine or with `eqy` per submodule before Phase 7.
- Hand-off for a faster host: `formal/s2_arb/equiv/make_package.sh [tag]`
  (default `equiv_s2arb_f1`) writes `build/handoff/<tag>.tgz`: pinned
  yosys + its libraries, both revisions' `rtl/h264/s2/`, `cut.ys`,
  `full.ys`, a `cut_broken.ys` negative control (gate built with
  `S2_BROKEN_ARB`, must fail), `run.sh` and a README
  (`formal/s2_arb/equiv/handoff/`).
