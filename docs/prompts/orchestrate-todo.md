# Session prompt: orchestrate the PLAN.md TODO list (work independent of Phase 7)

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`). The board is a PYNQ-Z1 (XC7Z020-1CLG400C).
It passes HDMI 1080p60 through bit-exactly with audio, and streams audio as
MPEG-TS to `mirrorctl`. A new H.264 core (Phase 6b, `rtl/h264/`) is
conformant in simulation. **Another session ("Phase 7 orchestration and
router divergence") is closing its timing and integrating it (Phase 7).**

Your job: work through the **"Later TODOs" in PLAN.md §3** and the loose ends
of Phase 6b, **limited to the tasks that do not collide with that session**
(listed below). Run the work **through subagents** (the Agent tool), one per
task, each with a self-contained brief copied from this file. Review each
result (diff, bench output, numbers) yourself before you tick anything or
start dependent work.

This file was written on 2026-12-12 from README.md, PLAN.md,
`docs/phases/06b-*.md`, the earlier prompts in `docs/prompts/` and a look
at the running sessions. Trust its notes. Read a source file only when a
task needs its details. **Don't `cat` whole docs:**
- `06b-results.md` is 2,458 lines;
- PLAN.md is 673 lines;
- use `grep -n '^#'` and `sed -n a,bp`.

---

## 1. Hard rules (CLAUDE.md, condensed; give every subagent these)

- Open toolchain only: Yosys → nextpnr-xilinx (openXC7) → Project X-Ray.
  No Vivado, no Xilinx IP. No Linux on the board; the ARM never touches
  pixels. Passthrough must never depend on the capture path. No HDCP.
- RTL: Verilog-2005 / the SystemVerilog subset Yosys accepts. Every RTL block
  gets a cocotb bench before hardware; show the bench catches a deliberately
  broken variant where that makes sense.
- Third-party code goes under `vendor/`. A modified copy lives in a fork
  (meatbag-18a) added as a submodule, with commits as meatbag-18a set in the
  submodule's local git config. No Docker or other containers: tools are
  pinned in `pynq/` (`debs.txt`, submodules, `install.sh`).
- **Never rename, delete or force-push branches.** Don't push the main repo
  unless the user asks.
- PLAN.md §13 (decisions log) is authoritative; don't reopen it.

## 2. User preferences (from memory and past sessions; follow them)

- Bring the user **plan-level decisions only**. Settle small parameters
  yourself and record them, and explain jargon in a phrase when you ask.
- **Tight loops:** runs of minutes, not hours. **Ask before anything over
  ~1 hour.** Size every run to answer one question. The ≥ 10⁸-MB stress run
  and big formal jobs are meant for a *quiet/faster machine*: package them
  as a hand-off for the user's faster host, as the P&R hand-offs did
  (`rtl/h264/eval/handoff/`), rather than running them on the VM.
- **P&R only when it answers something.** No seed sweeps.
- **Board time is the user's.** They run board tests. Loading a bitstream
  replaces their running passthrough, so say so first.
- Scratch tools get committed (e.g. `sim/<area>/tools/`) with a README and
  a reference from the results doc.
- Status updates: short per-agent tables with ETAs.
- No licensing work (private project), and no advice about the Qubes setup.

## 3. Machine rules: the VM is shared and currently loaded

- Debian 13 AppVM, **2 vCPUs, ~5.8 GB RAM, 1 GB swap**. Root FS resets on
  reboot: `pynq/install.sh`, then `source pynq/env.sh` in every shell.
- **At the time of writing:**
  - the Phase 7 session's cp14 nextpnr job runs on the VM
    (`build/cp14_vm/`, ~830 MB placing, ~1.8 GB when routing);
  - ~1.5 GB RAM is available and swap is full.
- **Never start nextpnr yourself while another runs**
  (`pgrep -f 'nextpnr-himbaechel --json'`; `pgrep -x` never matches).
  Better: **don't run nextpnr at all without asking the user**. The other
  session schedules P&R.
- Everything heavy at `nice -n 19`. Before a Verilator build (~370 MB,
  ~3 min) or a yosys/sby job, check `free -m`: start it only with ≥ 1.5 GB
  available, and never more than one heavy job of yours at a time.
- A safety hook blocks `rm -rf $VAR/...`; write `"${VAR:?}"/...`.
- Build dirs: give each agent its own tag
  (`H264_BUILD_ROOT=build/h264/cocotb_todo_<tag>`,
  `OUT=build/h264/vl_core_todo_<tag>`) so you don't clobber the other
  session's `build/` trees.
- Don't touch: `build/cp14_vm/`, `build/handoff/`, `build/wt_X`,
  `build/wt_Y` (the other session's worktrees), or any `build/h264/pnr_*`.

## 4. Staying out of the Phase 7 session's way

The Phase 7 session owns these; **don't edit them on `master`**:
- `rtl/h264/**` (the core: timing closure is live, and cp14's netlist comes
  from it);
- `rtl/top/**`, `rtl/h264/eval/**` (pnr.sh, handoff), `constraints/**`;
- `sw/pump/**`, `mirrorctl/**`, `tools/p5_*`;
- `docs/phases/07-*.md`, `docs/h264-core.md`;
- the timing sections of `docs/phases/06b-results.md`;
- the nextpnr fork (`pynq/src/nextpnr`, `vendor/nextpnr.md`).

Mechanics:
- **Commit by explicit path**, never `git add -A`: other sessions leave
  uncommitted work in the tree. Before editing a shared file (PLAN.md,
  `docs/phases/06b-hardh264-extensions.md`, `docs/phases/README.md`,
  `rtl/hdmi/**`, `pynq/install.sh`), run `git status --short <file>`. If it
  has uncommitted changes you didn't make, stop and ask the user.
- **Core RTL changes** (quality tasks Q1/Q2) happen in a **separate git
  worktree on a new branch**, e.g.
  `git worktree add build/wt_todo_me -b todo/coarse-me master`. They are
  **not merged into `master`** until the user says so, after Phase 7 closes
  timing: they would change the netlist under closure and cost area in a
  design at ~70 % LUT positions. Creating a new branch is fine; never
  rename or delete one.
- Results go in a **new file `docs/todo-results.md`** (one section per
  task). This avoids edit collisions in `06b-results.md` and
  `07-results.md`.
- **PLAN.md edits:**
  - small status notes under the matching TODO bullet, e.g. "harness
    done, see docs/todo-results.md";
  - anything that changes a plan or a decision is a proposed diff for the
    user.

## 5. The tasks

Priorities: S, F1, R, H first (they unblock or close Phase 6b items), then
Q1/Q2 (model work now, RTL on a branch), and P last (lowest priority, by the
user's own words).

### S: long randomised stress of the new core (harness + hand-off)
- **Source:** PLAN.md "Later TODOs (verification)", third bullet; the 06b
  checklist item "Stress mode in the Verilator bench"
  (`docs/phases/06b-hardh264-extensions.md` ~line 157). It is no longer an
  exit criterion (user, 2026-12-11), but it is wanted before the core spends
  long hours on hardware.
- **State:** `sim/hardh264/stress.py` exists, but it drives the **old** core
  (`sim/hardh264/verilator/tb.cpp`; random sizes, content, QP, input gaps,
  watchdog; intra only; "no output back-pressure"). The new core's bench is
  `sim/h264/verilator/tb_core.cpp`. Build it with
  `OUT=build/h264/vl_core_<tag> sim/h264/verilator/build_core.sh`. Its CLI
  matches the old `tb`, plus these env vars:
  - `TB_IDR_INTERVAL`, `TB_P`;
  - `TB_GAP_MAX` (input gaps), `TB_BP` (NAL back-pressure: the new core has
    `nal_ready`);
  - `TB_SEED`, `TB_WD_LIMIT` (watchdog);
  - a C++ reference-store memory model (latency, slow memory).

  The regression harness `sim/hardh264/regress.py --profile new --tb
  <tb_core>` already checks ffmpeg-exactness (decoded == recon, every
  frame).
- **Do:**
  1. Extend `stress.py` (or add a `--core new` mode) for `tb_core`:
     - I and P frames with a random IDR interval;
     - random QP per frame;
     - random input gaps, NAL back-pressure and slow/variable memory latency;
     - content that moves (pans, including ones beyond the ±32 × ±16 search
       range, and scene cuts), so the P path and intra-in-P are exercised;
     - watchdog on every frame;
     - failing cases kept with their inputs.

     Conformance: plain decode (deblocking is off, so no `skip_loop_filter`)
     == recon.
  2. Smoke test: ~20k MB with a couple of seeds, plus a run on a
     deliberately broken build (`run_variant.py` / a `BUG=` define) to show
     it fails. Measure MB/s on the VM.
  3. Write a hand-off package for the ≥ 10⁸-MB run on the user's faster
     host, following `rtl/h264/eval/handoff/make_package.sh`:
     - self-contained: Verilator binary or sources plus build script, the
       pinned ffmpeg requirement, seeds, a README, SHA256SUMS;
     - output in `build/handoff/stress_<tag>/` (a new directory: don't
       touch existing ones);
     - include an estimate of the run time from the measured MB/s.
- **Done when:**
  - the harness is committed (`sim/hardh264/`) with its README updated;
  - smoke and broken-variant results are in `docs/todo-results.md`;
  - the package is built;
  - the user has the command to run.

  **Don't** run the long run on the VM.

### F1: S2 quantiser-arbiter refactor equivalence (finish the check)
- **Source:** PLAN.md "Later TODOs (verification)", first bullet.
- **State:**
  - What was compared: `s2_qarb` extracted from `s2_xform` in 0e0a5e5,
    against 38a1c62.
  - `formal/s2_arb/equiv/full.ys` (full flattened equivalence) didn't
    converge in ~30 min on the loaded VM.
  - `equiv/cut.ys` (glue + arbiter, unchanged submodules cut) proves
    427/427 `$equiv` cells.
  - Runner: `formal/s2_arb/equiv/run.sh`.
  - Tools: yosys v0.71 + `yosys-smtbmc` + `sby` in `pynq/opt/bin`, z3
    from Debian. **eqy is not installed.**
- **Do:** pick the cheapest way to a complete answer:
  - (a) an eqy per-submodule partition. That needs eqy pinned in `pynq/`:
    a submodule at the tag matching yosys v0.71, plus an `install.sh` step.
    That is a toolchain change: allowed, but keep it one small commit and
    check `pynq/install.sh` for others' uncommitted edits first;
  - (b) or a hand-off package of `full.ys` for the faster host.

  Read only from `rtl/h264/` (via `git show <rev>:path` / `git archive`);
  don't edit it.
- **Done when:**
  - full equivalence is proven, or the hand-off package is ready with a
    command;
  - the result is in `docs/todo-results.md`;
  - the PLAN.md bullet has a status note.

### F2: formal proofs of the arbiters and schedulers (ask first)
- **Source:** PLAN.md "Later TODOs (verification)", second bullet.
  - Spec: `docs/h264-core.md` §5.
  - Toy proof: `formal/toy/` (round-robin arbiter, k-induction, cover task,
    broken variant as `expect fail`).
  - Conventions: `formal/README.md`.
  - Started: `formal/s2_arb/s2_arb.sby.wip` + `s2_arb_fv.v`.
- **The user deferred this on 2026-12-11 "to keep the shared VM free".**
  Ask the user before starting it. Offer:
  - writing the properties now and running only shallow BMC on the VM;
  - leaving the k-induction runs for the faster host (hand-off package).
- **Properties:**
  - grant one-hot;
  - grant only to a requester;
  - grant held for the whole transaction;
  - bounded liveness.
- **Targets:** `s2_qarb`, the S3 packer input arbiter
  (`rtl/h264/h264_pack_arb.v`), the I4x4 wavefront scheduler (in
  `rtl/h264/s2/`) and the core scheduler.
- **Don't add `ifdef FORMAL` assertions inside `rtl/h264/` files** (that is
  the other session's tree). Put them in wrapper/checker modules under
  `formal/<job>/` that instantiate the RTL unchanged, like `s2_arb_fv.v`.
- **Done when:** each target has a `.sby` with prove + cover + broken
  variant, and the results (or the hand-off) are recorded.

### R: Phase 6b `repro.sh` cases (an exit criterion still open)
- **Source:** `docs/phases/06b-hardh264-extensions.md`, exit criteria: "All
  `repro.sh` cases report ok". Script: `sim/hardh264/bugs/repro.sh`. The
  HH-1/2/3/7 cases are noted ok individually; GHDL v6.1.0 and
  ghdl-yosys-plugin come from `pynq/`. The VHDL is `vendor/hardh264`, the
  fork.
- **Do:** run all cases (light: GHDL), and record the output.
- While there, check two other 06b checklist items against reality:
  - "cocotb environment for block-level tests": the new core's benches are
    `sim/h264/run.py`, so this is probably done;
  - "update PLAN.md §3": §3 already has an "As built" paragraph.

  Propose the ticks with evidence. Applying them (and the 06b status line
  in `docs/phases/README.md`) is the orchestrator's job, after the
  `git status` check.
- **Done when:** the repro output is in `docs/todo-results.md` and the tick
  proposals are made.

### H: cold-start HPD
- **Source:** PLAN.md "Later TODOs (HDMI)"; `docs/phases/03-results.md`
  ~line 104 ("Cold-start HPD issue") and ~line 263.
- **Symptom:**
  - The board is powered with the source (AMD NUC) and the TV already
    connected, then the bitstream is loaded. The source shows no picture
    until BTN2 (200 ms HPD drop) or a re-plug.
  - Holding the source HPD low for 1 s after configuration (b41bd8e)
    didn't help.
  - Reloading the bitstream on a running board recovers by itself.
- **Ideas listed:**
  - a longer or repeated HPD pulse;
  - an HPD drop once the RX first locks, or once the proxy has served its
    first EDID;
  - a pull-down on the HPD pin while the PL is unconfigured (XDC/pin state
    before configuration; no hardware purchase or rework allowed).
- **Files:** HPD logic is in `rtl/hdmi/edid_proxy.v` and
  `rtl/hdmi/top/hdmi_rx_board.v`; pins in `constraints/pynq_z1_hdmi.xdc`.
  - `hdmi_rx_board` is also in the Phase 7 combined top, and that session
    edited it recently (DEBUG parameter, eye map). Keep the change small and
    port-compatible: no new ports; a parameter with the old behaviour as
    the default is best.
  - Check `git log -3` and `git status` on those files first.
  - An XDC change to `constraints/` is the other session's file: propose
    it to the user, don't commit it.
- **Do:**
  1. Work out from the code and `03-results.md` why a cold start differs
     from a reload, e.g. the source's HPD/EDID read state machine, the
     5 V/DDC timing, or the pin state during configuration.
  2. Pick one or two candidate fixes and simulate them (`sim/hdmi/run.py`,
     a cocotb bench for the HPD sequencing).
  3. Build `hdmi_passthrough_top` with `rtl/hdmi/build.sh` **only after
     asking**: it runs nextpnr. Wait until no nextpnr is running and the
     other session agrees through the user.
  4. Hand the bitstream to the user with a one-paragraph board test:
     cold power-up with everything connected, then no BTN2.
- **Done when:** the user reports the board result, and a fix that works
  is committed (or the findings are recorded).

### Q1: coarse motion search (model first; RTL on a branch)
- **Source:** PLAN.md "Later TODOs (quality)", first bullet.
- **Problem:** v1's predictive ME refines only ±2 pel around its
  candidates: zero, mvp, A/B/C and co-located. In the model, a uniform
  10 × 6 pel/frame pan codes 99 % intra, and a (−4, 2) pan 32 %.
  - Track P checks: 582e892.
  - Models: `sim/h264/models/` (`me.py`, `mvpred.py`, `refstore.py`).
  - Design: `docs/h264-pframes.md`.
  - RTL: `rtl/h264/p/p_me.v`, `p_s1.v`.
  - S1 has room for ~5 more 4-cycle candidates before 1080p60 gets tight.
  - The P floor is ~129 cycles/MB; P&R is closing at ~72 MHz on the
    group-average budget, so **cycles/MB must not rise**.
  - MV range: ±32 × ±16, even MVs.
- **Do:**
  1. In the Python model only, compare 2–3 candidate schemes:
     - a few long-range/global-MV candidates (e.g. the previous frame's
       dominant MV);
     - a coarse ring;
     - a subsampled pre-search.

     Measure % intra and BD-rate on pans and on the corpus
     (`sim/h264/eval_6b.py`, crowd_run/old_town/minecraft at 1080p,
     QP 20/26/32/38, IDR-10, 10 frames: the step 9 set).
  2. Estimate the LUT and cycle cost.
  3. Recommend one scheme. Because this costs area in a tight design, the
     go-ahead for RTL is a **user decision**: bring it as a short table.
  4. Only with the go-ahead: implement it in the worktree branch
     (`todo/coarse-me`):
     - cocotb `test_p_me.py` / `test_p_s1.py` plus a broken variant;
     - `regress.py --quick --profile new` 54/54;
     - cycles/MB unchanged.

     Don't merge it.
- **Done when:** the model results and the recommendation are in
  `docs/todo-results.md`, and the RTL (if approved) is on the branch with
  its benches passing.

### Q2: odd integer MVs with bilinear chroma MC (model first; RTL on a branch)
- **Source:** PLAN.md "Later TODOs (quality)", second bullet; 06b checklist
  ("does not block the exit").
- **State:**
  - `p_refwin` already has `EVEN=0`, a general aligner (one more mux level).
  - Needed: bilinear chroma interpolation in `p_mc.v` (odd luma MV → chroma
    at ½-sample positions, 1/8 units per the standard) and the 16-point
    refinement ring in `p_me`.
- **Do:**
  1. Model the change first (`sim/h264/models/`) and measure the BD-rate
     gain on the step 9 set.
  2. Then RTL in a worktree branch (`todo/odd-mv`; it can share Q1's if
     they touch the same files: decide), with cocotb, the 54/54 regression
     and cycles/MB.

  Q1 and Q2 both touch `p_me`: run them one after the other, or in one
  branch, never as two parallel writers. Same merge rule as Q1.
- Half/quarter-pel luma stays a stretch item: don't start it.

### P: passthrough picture with fork-built bitstreams (lowest priority, offline)
- **Source:** PLAN.md "Later TODOs (quality)", last bullet ("Maybe").
- **Board A/B on `hdmi_passthrough_top` at 1080p60 RGB:**
  - the eye-map RTL built with the fork binary (T2 carry DI bypass on,
    2,364 DIs) looked blurry/mosaic and dropped out at the TV;
  - the same RTL with the original openXC7 binary looked normal;
  - the old RTL with the fork (2,383 bypassed DIs) looked fine, "maybe
    slightly worse".

  The input side was clean in all three.
- **Images:**
  - `build/hdmi/pt_X_eyemap_orig/`;
  - `build/hdmi/pt_Y_prev_fork/`;
  - `build/hdmi/hdmi_passthrough_top_eyemap/`.
- **Also relevant:**
  - fork binaries in `pynq/opt/bin/` (`nextpnr-himbaechel`, `.orig`,
    `.f29e8ae`, `.dce200b`), with provenance in `vendor/nextpnr.md`;
  - the newer `-o carry-trim=on` (board-checked with `carry_test_top`).

  This matters to Phase 7, whose cp14 uses the fork with carry-trim.
- **Do (read-only, no P&R):**
  - diff the output (TX) path between the fork and the original build:
    FASM features or the routed JSON, if present in the build directories
    (Project X-Ray tools such as `bitread`/`segmatch` are in
    `pynq/opt/bin`; there is no `fasm2frames` binary there);
  - look for carry DI on the AX–DX bypass pins, FF D-bypass collisions in
    the same slice, and the timing reports on those nets.
- **Done when:** the findings are in `docs/todo-results.md`. If they point
  at a fork bug, tell the user; a fix belongs to the fork and to the Phase 7
  session.

### Not in scope here (say so if asked)
These belong to the Phase 7 session or wait for it:
- **"Later TODOs (timing)", all of it:**
  - critical paths;
  - placement density, `-o replicate=on`, fanout trees;
  - K = 4 CAVLC / I-frame peak;
  - S2 port throughput;
  - nextpnr options.

  It is the same RTL and the same P&R queue as the live closure.
- **Tooling T1:** done (fork `dce200b`).
- **Stretch items:** the 6 diagonal Intra 4×4 modes; half/quarter-pel.
- **Mode B (JPEG-LS):** parked by the user.

## 6. Parallelism and order

| Wave | Run together | Why it's safe |
|---|---|---|
| 1 | **R**, **P**, Q1 model study, H analysis + sim | Light (GHDL, Python, reading); different files |
| 2 | **S** (Verilator builds), **F1** | One heavy job at a time on the VM (check `free -m`); S in `sim/hardh264`, F1 in `formal/` |
| 3 | Q1 RTL → Q2 (one writer on `rtl/h264/p/`, in a worktree); F2 if the user agrees; the H build when nextpnr is free and the user agrees | Gated on user decisions |

If the cp14 router is running (≈ 1.8 GB), hold wave 2's Verilator builds
until it ends or there is ≥ 1.5 GB free.

## 7. Working rules for subagents

- Each subagent gets:
  - sections 1, 3 and 4;
  - its own task section;
  - the build-dir tag it must use;
  - "commit by explicit path; don't push; no `git add -A`".
- It commits its own finished work with numbers in the message and the
  report: bench counts, MB/s, BD-rate, proof status. Commit messages end
  with the session's attribution line.
- Before reporting done, it shows a deliberately broken variant failing,
  where that makes sense.
- It asks the orchestrator (not the user) about implementation details. The
  orchestrator brings only plan-level questions to the user, batched, each
  with a recommendation.
- At the end, the orchestrator summarises per task, against the "Done when"
  lines: done and verified, simulated only, handed off, or waiting on the
  user.
