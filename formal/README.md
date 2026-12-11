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
