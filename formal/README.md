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
  defines it), except for `rtl/h264/**`: there they live in a harness
  module under `formal/<job>/` that instantiates the RTL unchanged. Where a
  harness needs an internal signal, the `.sby` script exposes it with yosys
  (`expose`; `expose -evert` turns submodule instances into ports, so the
  harness plays the submodules), and broken variants are made the same way
  (`connect -set`) or with the RTL's own `` `ifdef `` variants. Start in
  reset with an `assume` in the first cycle.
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
| `s2_arb/s2_arb.sby` | S2 quantiser port arbiter (`rtl/h264/s2/s2_qarb.v`) in `s2_arb_fv.v`: abstract AC / DC requesters with fairness bounds; one-hot grant, grant only to a requester, held to the owner's done, writes only from the owner, bounded response | see F2 in `docs/todo-results.md` |
| `pack_arb/pack_arb.sby` | S3 packer input arbiter (`rtl/h264/h264_pack_arb.v`, N = 3) in `pack_arb_fv.v`: one-hot grant, transfers only from an allowed source, held for the whole transaction, master valid/ready, mux, bounded response; `allow` as the sequencer drives it, or free (`prove_any`) | see F2 |
| `ipred_sched/ipred_sched.sby` | S2 wavefront issue scheduler (`rtl/h264/s2/s2_ipred.v`) at its ports (`ipred_sched_fv.v`): block rows held, one owner per s2_xform slot, issue only with the intra inputs reconstructed, recon MB position, `mb_done` order; liveness under a fair environment (`live`) | see F2 |
| `core_sched/core_sched.sby` | core scheduler: `rtl/h264/h264_core.v` glue with its blocks everted (`core_sched_fv.v`): record join S1/P/S2/S3, pixel broadcast, S1 rows in order, frame done/busy, normal frame end = W × H MBs, watchdog bound | see F2 |

The `ipred_sched` and `core_sched` jobs check port-level properties; their
unbounded task (`prove`) uses `abc pdr` instead of k-induction (no
hand-written invariants over the RTL's internal state), and `bmc_deep`
(more than one MB of handshakes) is the fallback the spec allows. Their
deep tasks are meant for a faster host: `formal/handoff/make_package.sh`
builds a self-contained package (tools, RTL copies, `run.sh`, README with
pass criteria) in `build/handoff/formal_f2/`.

## Related checks (not in `run.sh`)

### `s2_arb/equiv/`: s2_xform before vs after the s2_qarb extraction

`formal/s2_arb/equiv/run.sh [cut|full] [GOLD_REV] [GATE_REV]` compares
s2_xform at 38a1c62 (before) with 0e0a5e5 (after) using yosys
`equiv_make`/`equiv_simple`/`equiv_induct`; work goes to `build/formal/`.
- `cut` (default): the unchanged submodules are cut (nets into them
  compared, nets out of them shared). Proven: 427 of 427 `$equiv` cells,
  about 1 min.
- `full`: whole datapath flattened. **Proven on a faster host
  (2026-12-12): 19,736 of 19,736 `$equiv` cells, 1,852 s, peak 1.6 GB**
  (hand-off package below; results in `docs/todo-results.md` F1). On the
  shared 2-vCPU VM it did not converge in ~30 min.
- Hand-off for a faster host: `formal/s2_arb/equiv/make_package.sh [tag]`
  (default `equiv_s2arb_f1`) writes `build/handoff/<tag>.tgz`: pinned
  yosys + its libraries, both revisions' `rtl/h264/s2/`, `cut.ys`,
  `full.ys`, a `cut_broken.ys` negative control (gate built with
  `S2_BROKEN_ARB`, must fail), `run.sh` and a README
  (`formal/s2_arb/equiv/handoff/`).
