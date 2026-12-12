# TODO results (PLAN.md §3 "Later TODOs", work independent of Phase 7)

One section per task from `docs/prompts/orchestrate-todo.md` §5. Written
by the TODO orchestration session; started 2026-12-12.

## F1: S2 quantiser-arbiter refactor equivalence

Status 2026-12-12: **done. The full equivalence is proven** on the faster
host (`full PASS`, 19,736 of 19,736 `$equiv` cells).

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
- **Faster host, 2026-12-12** (`build/handoff/equiv_s2arb_f1_results/`:
  `RESULTS`, `run.log`, `out/*/equiv.log`; `run.sh` exit "all as
  expected"):

  | check | result | time | peak RSS | `$equiv` cells |
  |---|---|---:|---:|---|
  | `cut` | PASS | 2 s | – | 427 proven, 0 unproven |
  | `cut_broken` (negative control) | FAIL, as it must | 2 s | – | 417 proven, 4 unproven |
  | `full` | **PASS** | 1,852 s | 1,553 MB | **19,736 proven, 0 unproven** |

  `full` spent most of its time in `equiv_induct`. `s2_xform` at 0e0a5e5
  (arbiter in `s2_qarb`) is equivalent to 38a1c62, whole datapath
  flattened. F1 is closed.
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

## H: cold-start HPD

Status 2026-12-12: **not reproducible; closed for now (user).** A cold
start with the existing passthrough bitstream got a picture without BTN2
(board check below). The autokick fix stays in the RTL, switched off
(`HPD_AUTOKICK = 0` everywhere, including `hdmi_passthrough_top`), with
its bench. If the issue comes back: set `HPD_AUTOKICK(1)` in the top,
build, and run the board test under "Pending" below.

- **Diagnosis.** Every configuration starts the FPGA in the same state:
  registers from their init values, 1 s HPD low, `edid_hold` until the
  TV's EDID is served, then HPD high. So at the first HPD rise after
  configuration the board is the same after a cold power-up as after a
  reload. The difference is outside the FPGA:
  - how long the PL was unconfigured: about 1 s on a JTAG reload, minutes
    from power-on. In that time the pin level is set by PUDC_B and the
    board, and DDC gets no answer;
  - what the source did before: a working link on a reload, gave up on a
    cold start.

  The 1 s low (b41bd8e) did not help, so the "100 ms was too short"
  explanation in `03-results.md` is wrong. BTN2 (a later 200 ms drop)
  always works. So the AMD source ignores the first rise after a cold
  power-up but acts on a second HPD cycle.
- **No XDC change.** A pre-configuration pull-down cannot be set from the
  XDC: PULLUP/PULLDOWN apply only after configuration, and before it the
  pull-ups depend only on the PUDC_B pin.
- **Fix candidate (4f5b274).**
  - The source-HPD logic moved verbatim into `rtl/hdmi/hpd_seq.vh`,
    included by `hdmi_rx_board` with the same register names.
  - New parameters: `HPD_CFG_LOW` (1 s), `HPD_DROP` (200 ms),
    `HPD_AUTOKICK` (0 = off) and `HPD_AUTOKICK_GAP` (4 s).
  - The defaults are proven equivalent to the old code (yosys
    `equiv_induct`, 30/30) and give the same `synth_xilinx` cell count
    (46).
  - Only `hdmi_passthrough_top` sets `HPD_AUTOKICK = 1`: one automatic
    200 ms drop after the source HPD has been high for 4 s in a row (an
    automatic BTN2). Cost: about 26 LUT and 34 FF.
  - `hdmi_capture_top` and `mode_a_draft_top` keep the defaults. Their
    build scripts already pass `-I rtl/hdmi`.
- **Bench.** `sim/hdmi/run.py hpd_seq` runs four copies from
  configuration (cold, reload, `edid_hold`, drops), with scaled times:
  PASS.
  - Every HPD edge is within 3 clocks of its expected time.
  - A source model with the cold-start behaviour (first rise after
    configuration ignored) gets a picture at 6.2 s; reload at 2.0 s.
  - Broken variants fail:
    - `BENCH_PARAMS='{"HPD_AUTOKICK": 0}'` (the old behaviour): no
      picture in the cold case;
    - an autokick count that doesn't restart when HPD goes low: fails
      the edge check;
    - repeating kicks: fail the edge check.
- **Other candidate, not implemented:** an HPD drop on the first RX lock
  after configuration. It is useful only if the board status shows the
  source starting TMDS after the first rise.
- **Board check 2026-12-12 (user), existing bitstream**
  `build/hdmi/hdmi_passthrough_top/` (05:34 build, 1 s HPD low, no
  autokick):
  - Setup: NUC on with its desktop up; board powered on and left ≥ 30 s
    unconfigured; then the bitstream loaded.
  - Result: **the picture came up without BTN2.** BTN2 afterwards blanked
    the picture and it came back, as expected.
  - Not captured: `hdmi_status.py` before the picture (the picture came
    first), and the NUC's display status while the PL was unconfigured
    (not readable).
  - So the cold-start failure (03-results, Phase 4 board run) does not
    reproduce every time. The difference may be how long the PL stayed
    unconfigured, or the NUC's state (desktop up vs booting or display
    asleep). Repeat runs varying one of these before building the
    autokick fix.
- **If the issue comes back** (not scheduled):
  - build `nice -n 19 rtl/hdmi/build.sh hdmi_passthrough_top` (runs
    nextpnr: needs the user's go-ahead, no other nextpnr running, and
    ≥ 1.5 GB free);
  - board test: cold power-up with source and TV connected, ≥ 30 s
    unconfigured, load, no BTN2; record `sw/jtag/hdmi_status.py` about
    2 s after the load and after the picture appears.

## F2: formal proofs of the arbiters and schedulers

Status 2026-12-12: harnesses, `.sby` files and a hand-off package
written (e3870e7). No new runs yet: the shared VM had < 400 MB free, so
the new wrappers have not been parsed by yosys. The package
(`build/handoff/formal_f2.tgz`) is preliminary: it is rebuilt after the
shallow VM runs, and its SHA changes then. Don't ship it before that.

| Target | Job | Properties | Tasks | Result |
|---|---|---|---|---|
| S2 quantiser arbiter `s2_qarb` | `formal/s2_arb/` | one-hot; grant only to a requester; held to done; writes only from the owner; bounded response | prove (k-induction, depth 18), cover, prove_broken (`S2_BROKEN_ARB`) | prove PASS (2026-12-11); cover and broken pending |
| S3 packer input arbiter `h264_pack_arb` | `formal/pack_arb/` | one-hot; transfer only from an allowed source; held for the transaction; master valid/ready; mux; bounded response (sequencer environment). With free `allow`: the safety subset only | prove, prove_any (k-induction, depth 8), cover, cover_any, prove_broken (lock tied to 0) | pending |
| I4x4 wavefront scheduler (`s2_ipred`, port level) | `formal/ipred_sched/` | rows held; one owner per s2_xform slot; issue only with the source and intra inputs reconstructed; recon MB position; `mb_done` order; liveness (fair environment) | VM: bmc 40, cover 40, prove_broken (`IP_BROKEN_DEP`). Host: prove (abc pdr), bmc_deep/live 200, cover_deep, bmc_broken_ovl | pending |
| Core scheduler (`h264_core` glue, blocks everted) | `formal/core_sched/` | record join S1/P/S2/S3; pixel broadcast; S1 rows in order; valid/ready into S1/S2; frame done/busy; a normal end has W×H MBs; watchdog bound | VM: bmc 24, cover 24, prove_broken. Host: prove (abc pdr), bmc_deep/cover_deep 160, bmc_broken_fifo | pending |

Interpretations, accepted by the orchestrator:
- **Core scheduler:** there is no separate scheduler module, so it is the
  `h264_core` glue with every block everted into an abstract model.
- **Wavefront "grant":** issuing a block; a "requester" is a block whose
  inputs are ready.
- **No k-induction for `ipred_sched` and `core_sched`:** their
  unbounded task is abc pdr instead, with bmc_deep as the fallback
  (spec §5 allows this).
- **`pack_arb` liveness assumes the sequencer's `allow`:** the arbiter
  picks the lowest index first, so with free `allow` one source can be
  starved by design.

Pending: the shallow VM runs (after cp14 V5 ends and ≥ 1.5 GB is free),
the fixes they need, the package rebuild and the timings in its README.
Then `./run.sh` on the faster host.
