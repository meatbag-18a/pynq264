# TODO results (PLAN.md §3 "Later TODOs", work independent of Phase 7)

One section per task from `docs/prompts/orchestrate-todo.md` §5. Written
by the TODO orchestration session; started 2026-12-12.

## F1: S2 quantiser-arbiter refactor equivalence

Status 2026-12-12: hand-off package built, full run pending on the faster
host.

- **Path:** hand-off package (option b). eqy was not pinned.
- **Package:** `build/handoff/equiv_s2arb_f1.tgz`, 17 MB, sha256
  `a69e254a7c1e7217ad5fa66ed80bb74ce8b57b5c2b1e594d23eff3268a7c46a3`.
  Built by `formal/s2_arb/equiv/make_package.sh` (commit 45640c6).
  - Contents: the pinned yosys 0.71+ (b4c586fd3) with its share dir and
    libraries; `rtl/h264/s2/` at 38a1c62 (before) and 0e0a5e5 (after);
    `cut.ys`, `full.ys`, and a `cut_broken.ys` negative control (after
    side built with `S2_BROKEN_ARB`; it must fail); `run.sh`, README,
    SHA256SUMS.
  - Host: x86-64 Linux, glibc ≥ 2.38 and GLIBCXX_3.4.32 (Debian 13+ or
    Ubuntu 24.04+).
- **Run on the faster host:**
  `tar xzf equiv_s2arb_f1.tgz && cd equiv_s2arb_f1 && ./run.sh`, then
  `cat RESULTS`.
  - Pass: `full PASS`, with 0 unproven `$equiv` cells in
    `out/full/equiv.log`. A `full FAIL` means "not proven" (`-seq 2` may
    be too weak), not necessarily "different".
  - Time: about 1 min each for `cut` and `cut_broken`. `full` is
    unmeasured: an estimated 0.5 h to a few hours on one idle core, up to
    ~4 GB RAM. It did not finish in ~30 min on the loaded VM.
- **VM status:** no proofs ran this session (under 0.5 GB free while the
  cp14 nextpnr ran). The `run.sh` flow was tested on an s2_qarb
  self-check: PASS 13/13; the broken build FAILed as expected.
- **Existing evidence:** `cut.ys` proves 427/427 `$equiv` cells, with the
  unchanged submodules cut and their outputs shared as free inputs.
  Between 38a1c62 and 0e0a5e5 every `rtl/h264/s2/` submodule source is
  byte-identical. The `s2_xform.v` diff only moves the arbiter into
  `u_arb` (new `s2_qarb.v`) and changes two comments; no submodule
  instance changes (checked by the orchestrator with `git diff --stat`).
  So the cut proof already implies equivalence of the whole design, and
  `full.ys` is a mechanical cross-check.
