# Session prompt: orchestrate the rest of Phase 6b (the mode A H.264 core)

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`). The board is a PYNQ-Z1
(XC7Z020-1CLG400C). It passes HDMI through bit-exactly and captures it to a
PC over GbE.

Your job is to finish **Phase 6b**: turn the vendored hardh264 encoder into
the mode A core. Run the steps below **through subagents** (the Agent tool):
- one subagent per task, each with a self-contained brief built from this
  file (copy the relevant sections into the brief; don't make subagents
  rediscover them);
- run tasks in parallel only where the dependency notes allow and they
  touch different files;
- review each result (diff, bench output, numbers) before you tick a
  checklist item or start the tasks that depend on it.

This file was written at the end of the session that did Phase 6b step 2
(all upstream bugs fixed, 2026-12-09/10). Its notes save you and your
subagents from re-reading the whole tree: trust them, and read a source
file only when a task needs its details.

## Read first (you; give subagents the parts they need)

- `CLAUDE.md`: hard constraints and conventions. In short:
  - open toolchain only: Yosys → nextpnr-xilinx → Project X-Ray. No Vivado,
    no Xilinx IP;
  - no Linux on the board, no containers, no extra hardware, no HDCP;
  - RTL is Verilog-2005 (or the SV subset Yosys accepts). **VHDL only inside
    the hardh264 fork** (`vendor/hardh264`). All new Phase 6b RTL is Verilog
    under `rtl/h264/`;
  - a cocotb bench for every RTL block before hardware, with bit-exact
    reference models (ffmpeg decode for H.264);
  - third-party code under `vendor/`. Modified third-party code lives in a
    fork added as a submodule;
  - never rename, delete or force-push branches.
- `PLAN.md` §3 (mode A), §9 (resource budget) and **§13, the decisions
  log: authoritative, don't reopen it**. The relevant decision
  (2026-12-09): extend hardh264 with Intra 16×16 and simple P frames
  (integer-pel ME, P_16x16 + P_Skip). **One core** does 1080p30, one slice
  per frame, in up to ~50 % of the LUTs.
- `docs/phases/06b-hardh264-extensions.md`: the phase file with its
  **design decisions** (one clock, 4 samples per cycle, 408-cycle budget,
  deblocking off, predictive ME ±32×±16, one reference frame in DDR,
  no-deadlock rules) and the step checklist. Tick items and update the
  status line as work lands. Measurements go in a new
  `docs/phases/06b-results.md`.
- `docs/phases/06-results.md`: the Phase 6 evaluation of the original core
  (throughput, resources, quality vs x264, the corpus). The headline
  numbers are summarised below.
- `docs/vendor-bugs.md`: all hardh264 and toolchain bugs, with causes and
  fixes. The lessons are summarised below.

## Environment (learned the hard way)

- The dev VM's root filesystem resets on reboot. Run `pynq/install.sh`
  (or `pynq/install.sh debs` if a tool fails to load a library), then
  **`source pynq/env.sh` in every shell** before any tool.
- **2 vCPUs, ~5 GB RAM.** Run one heavy job (simulation sweep, P&R, corpus
  run) at a time. Never rebuild `build/h264/vl/tb` while a run is using it.
- **Run length:** the user does not want multi-hour runs.
  - A 4-hour stress run was stopped after 3 minutes because the smoke run
    had already answered the question.
  - Size runs to answer the question: minutes, not hours.
  - Ask before anything that will take over ~1 hour.
  - For runs of a few minutes or more, run in the background and give
    short status updates.
- **No placer-seed sweeps** (user decision). If timing fails, fix the
  critical path in the RTL.
- The working tree may hold **other sessions' uncommitted work** (e.g.
  Phase 4 HDMI/audio files under `rtl/hdmi/`, `sim/hdmi/`, `sw/jtag/`).
  Commit only files your task changed. Never `git add -A` at the top level.
- A safety hook blocks `rm -rf $VAR/...`. Write `"${VAR:?}"/...` or a
  literal path, or avoid the removal (re-running `ghdl -a` overwrites a
  work library anyway).
- Simulation speeds, for sizing runs:
  - Verilator model of the current core: ~620k CLK2/s, about 11 s per
    1080p frame;
  - GHDL behavioural model: ~4.4k CLK2/s, about 27 min per 1080p frame.
    Use it only for small frames or to localise a bug with assertions;
  - cocotb + GHDL block benches: ~200k ns of sim time per second;
  - the stress harness: ~670 MBs/s on 2 cores.

## Git and the hardh264 fork

- The main repository works on `master`. Commit each finished task with a
  message saying what and why, ending with the session's attribution line.
  **Don't push unless the user asks.**
- `vendor/hardh264` is a submodule: the fork
  https://github.com/meatbag-18a/hardh264. Its remote `origin` is the fork
  and `upstream` is bcattle/hardh264. Branch `master`, at `40209c3` (pushed)
  when this was written.
  - Commit there as meatbag-18a. This is already set in the submodule's
    local git config; never change the global config, and never rewrite
    upstream commits.
  - **One commit per bug or topic in the fork** (user rule). Then a
    main-repo commit bumps the submodule and records the new fork commits
    in `vendor/hardh264.md`.
  - Push the fork **only when the user says so**. Then push it before the
    main repo, so the submodule pin is fetchable.
  - Fork files use **CRLF** line endings. Edit them with tools that
    preserve CRLF (e.g. Python reading and writing bytes). Check
    `git diff --stat` for whole-file rewrites before committing.
- Phase 6b's new RTL is **not** in the fork. It is new Verilog in this
  repository (`rtl/h264/`). The fork stays the place for fixes to reused
  hardh264 VHDL (`h264cavlc`, `h264tobytes`, …).

## What exists now (all verified)

### The current (old) core

hardh264 intra-only core:
- Intra 4×4 with V/H/DC only, chroma DC only, CBP always 47, every frame
  an IDR;
- ~825–930 CLK2/MB, up to ~1,400 under CAVLC back-pressure;
- two clocks: CLK2 = 2 × CLK, rising edges aligned;
- Fmax ~116 MHz;
- ~4.4k LUT + 0.8k LUT-RAM, 3.1k FF, 2 RAMB18, 2 DSP48.

**All known upstream bugs are fixed:**
- HH-1 to HH-8 (fork commits `e5cfddd` … `40209c3`, listed in
  `vendor/hardh264.md`);
- the 1080p corpus re-run: **40/40 points conformant, no hangs**
  (`build/h264/runs/*_6b/`);
- CIF noise at QP 0–51: conformant;
- ~196k MBs of randomised stress: clean.

The old core is the **intra baseline** to compare against and the source
of reusable blocks. Phase 6b replaces its front end.

### Key files (one line each; read only what your task needs)

- `rtl/h264/h264_intra_core.v`: Verilog glue around the fork's VHDL
  entities. It has:
  - the HH-3 luma/chroma tag FIFO on `coretransform` (a pointer FIFO, push
    at the first input row, pop after the 16th output);
  - an `ALIGN_VALID` input, pulsed after `XBUFFER_DONE` at the end of a
    slice;
  - `MBX_BITS = 7` (frames up to 2048 pixels wide);
  - its ports (luma/chroma input in MB order, 4 pixels per beat,
    `READYI`/`STROBEI`; NAL bytes out; reconstruction out) are listed at
    the top of the file.
- `rtl/h264/import_hardh264.sh`, `rtl/h264/hardh264.ys`: import the VHDL
  one entity per yosys process (GH-2), one RTLIL file per entity and
  generic set (`h264dctransform_together`, `h264dequantise_la2`).
- `rtl/h264/eval/pnr.sh` (+ `h264_timing_top.v`, `pynq_z1_timing.xdc`):
  synth_xilinx → nextpnr-xilinx for resources and Fmax. It generates the
  xc7z020 chipdb on first use (~77 s).
- `sim/hardh264/build.sh`: builds the per-entity RTLIL
  (`build/h264/il/`), the netlist (`build/h264/yosys/`), the Verilator
  model `build/h264/vl/tb`, and the GHDL library `build/h264/ghdl/`.
  Takes ~30 s.
- `sim/hardh264/verilator/tb.cpp`: cycle-exact C++ bench of the netlist,
  an exact translation of the VHDL bench.
  - Usage: `tb W H NFRAMES QP FEEDDELAY in.yuv out.264 rec.yuv`.
  - Watchdog: exit code 3 after 200k CLK2 cycles with no output.
  - Stress options in the environment: `TB_SEED`, `TB_GAP_MAX`,
    `TB_QP_RANDOM`.
- `sim/hardh264/h264enc_tb.vhd`: GHDL behavioural bench (same feeder).
  Its "two strobes clash: …" assertions name the signals.
- `sim/hardh264/run.py`: clip → encode at QPs → conformance → PSNR/SSIM,
  bitrate, CLK2/MB, optional x264 curves (`--x264`). Outputs go to
  `build/h264/runs/<name>/results.json`. `table.py` makes the markdown
  table.
- `sim/hardh264/h264hdr.py W H`: prints SPS+PPS matching the old core:
  - Baseline, Level 5.1, POC type 2, `log2_max_frame_num_minus4 = 0`;
  - `pic_init_qp = 26`, no deblocking control;
  - VUI full range and BT.709, cropping.
  The new core needs `num_ref_frames = 1` and deblocking control present.
- `sim/hardh264/stress.py --mbs N --seed S`: random sizes and content,
  per-frame QP 0–51, input gaps and stalls.
  - Every frame must finish and be conformant.
  - Failures are kept in `build/h264/stress/<run>/fail/` with their input.
  - `STRESS_TB=<binary>` points it at another model, e.g. to prove that it
    catches a known-bad build.
- `sim/hardh264/cocotb/run.py [bench]`: GHDL + cocotb benches of fork
  entities.
  - `cavlc` checks `h264cavlc` against `cavlc_model.py`, an **independent
    Python CAVLC encoder** written from the standard's tables. It covers
    16-, 15- and 4-coefficient blocks and has been validated against the
    RTL on thousands of blocks; reuse it for Intra 16×16 DC/AC blocks.
  - `dctransform0` / `dctransform1` check `h264dctransform` with
    `TOGETHER` 0/1.
- `sim/hardh264/bugs/repro.sh [ID…]`: one line per bug, `ok` or
  `BUG PRESENT`.
  - It also runs `skeleton_tb.vhd` (the fork's `h264topskeleton`) and
    upstream's `tests/h264topsim.vhd`, both fixed and runnable.
  - Run it after any change to the fork. All HH cases must say ok; the
    GH-* toolchain cases still say BUG PRESENT, which is expected.
- `sim/hardh264/vcdq.py FILE.vcd T0 T1 SIG…`: signal transitions from a
  GHDL VCD in a time window (fs units), for debugging hangs.
- `sim/hdmi/run.py`: the pattern for **Verilog** cocotb benches (Icarus
  through `cocotb_tools.runner`, `-g2012 -DSIM`). Use it for new Phase 6b
  Verilog blocks; Verilator is fine for big integration benches.
- `docs/bug-reports/`: ready-to-file reports for GH-1 (GHDL) and GH-2/3
  (ghdl-yosys-plugin, GH-3 related to their #136). Not filed. The user
  files them; don't file anything yourself.
- `build/corpus/`: the Phase 6 clips. Each `clip30.y4m` is the 30 fps
  version (every 2nd frame) of:
  - `crowd_run_1080p50`;
  - `old_town_cross_1080p50`;
  - Xiph `MINECRAFT` and `CSGO`.
  The synthetic sources are lavfi strings; the full list, including the
  VHS-style filter chain, is in `build/h264/runs/*_6b/results.json`
  (`source`).

### Conformance check (how "correct" is decided)

- Prepend `h264hdr.py` output to the slices.
- ffmpeg decodes with `-v error -xerror`: **no output at all** allowed.
- The decoded frames must equal the encoder's reconstruction **byte for
  byte**.
- **Intra-only (old core):** decode with `-skip_loop_filter all`. The old
  streams cannot disable deblocking, and with intra-only it is a pure
  post-filter.
- **P frames (new core):** the stream must disable deblocking
  (`deblocking_filter_control_present_flag = 1`,
  `disable_deblocking_filter_idc = 1`). Then a plain decode must equal the
  reconstruction for every frame, with no `-skip_loop_filter`. A mismatch
  in a P frame usually means the MV predictor, the skip derivation or the
  reference handling.

## Lessons from Phase 6 and 6b step 2 (apply them)

1. **Timing-dependent desyncs come from protocol assumptions.** HH-2
   looked like a quantiser arbitration problem. The real cause was a
   feeder that broke "NEWLINE before the row's first STROBEI".
   `intra8x8cc` and `intra4x4` give `STROBEI` priority over `NEWLINE`, so
   strobes during `NEWLINE` are wiped by the next idle cycle.
   - Any feeder, including Phase 7's raster→MB converter, must not feed a
     row's chroma before its `NEWLINE`.
   - To localise a hang: dump a VCD from GHDL around the first assertion
     and trace the handshakes back with `sim/hardh264/vcdq.py` (prints the
     transitions of chosen signals in a time window; `scope.name` reaches
     into instances). That found the cause in a few queries.
2. **Shared counters and registers between the input and output sides of a
   block are a bug class.** That was HH-8 in `h264dctransform`. A `READY`
   computed from registered state can also be cycles late (HH-8: two
   cycles, because inputs pass through an `enablei` register). The new
   design's valid/ready-everywhere rule exists for this. Bench every
   handshake with a protocol-checking cocotb test, and write a test that
   fails on the old behaviour before you trust it.
3. **Prove the test catches the bug.** Every new test was run against the
   unfixed RTL first (`git stash` in the submodule, rebuild, run, pop). The
   first random CAVLC stress missed HH-1 until the generator produced runs
   ≥ 8 followed by short dense blocks.
4. **A/B every "behaviour-preserving" change:**
   - same input through the old and new builds;
   - compare streams, reconstruction and the per-frame `FRAME … clk2=`
     lines;
   - keep a copy of the old `tb` binary in the scratchpad.
   The CIF noise sweeps (`build/h264/bugs/sw_*`, 2 clips × QP 0–51) make a
   good A/B set.
5. **GHDL synthesis ≠ simulation for `std_logic_signed` compares with
   integers out of the vector's range** (GH-1). In any VHDL you touch,
   compare against bit-string literals (`x"F"`), never integers. New RTL is
   Verilog anyway.
6. **ghdl-yosys-plugin:** import each entity in its own yosys process
   (GH-2: `-g` overrides leak into later commands, sometimes silently
   giving a wrong generic). Never use `ghdl -read` with Verilog
   instantiating generic VHDL (GH-3: crashes).
7. **CAVLC output format** (for the new bitstream writer that feeds
   `h264tobytes`):
   - `VE` holds 25 bits, right-aligned, and `VL` can be up to 31: bits
     above `VE`'s top are zeros (level escapes are 28 bits).
   - `h264tobytes` packs "wide bits", inserts emulation prevention,
     accepts ~20 more words after `READY` drops, and does the end-of-slice
     stop bit and alignment through a special `VE`/`VL` pattern (see the
     glue's `tobytes_*` muxing).
   - `h264cavlc` takes a block in **reverse zigzag** order as 16, 15 or 4
     values with `ENABLE` high, honours `READY`, and needs `NIN` (nC) during
     input. Since HH-1 it has three internal banks, so up to three blocks
     can be in flight.
8. **Chroma QP:** chroma uses QPc = Table 8-15(QPy) (`chroma_qp_index_offset
   = 0`), carried per sample down the pipeline. The fork's
   `h264quantise`/`h264dequantise` have `CHROMA`/`CHROMAO` ports. The scale
   step must cover QP/6 = 8 (QP 48–51, HH-7).
9. **cocotb + GHDL runner quirks** (`sim/hardh264/cocotb/run.py` handles
   them all):
   - GHDL flags go in `build_args` *and* `test_args`, which go before the
     toplevel; simulation options such as `--assert-level=error` go in
     `plusargs`;
   - generics go in `parameters=`;
   - set `test_dir` to the build directory, with the test modules on
     `PYTHONPATH`;
   - drive inputs and sample outputs on the **falling** edge;
   - check the protocol against the value **you** drove a cycle earlier, in
     one coroutine; two coroutines racing on the same edge gave false
     failures.
10. **Old-core throughput:** stalls come from CAVLC back-pressure on busy
    blocks (> ~1,100 bits/MB), and ~4.5 % of cycles are row-end drain
    (`NEWLINE` only after `XBUFFER_DONE`). The new design removes the
    row-end drain and must not let CAVLC stall the front end below
    1,100 bits/MB.
11. **Old-core Fmax** (116 MHz): the critical path was `h264buffer` BRAM
    output → adder carry chain. Register BRAM outputs in new RTL.
12. Unexplained: a few Phase 6 artifact bitrates differ slightly (< 1 %)
    from today's runs, e.g. old_town QP 20. Before-and-after builds give
    byte-identical output on the same input, so the fixes are not the
    cause; most likely the inputs or script versions changed. Use the
    `*_6b` runs as the baseline, not the Phase 6 artifacts.

## Steps and their order

Step numbers follow `06b-hardh264-extensions.md`. The weeks there are
human estimates; size subagent tasks so each ends in something testable.

### Track T: test infrastructure (step 1 leftovers; start now, small)

T1. **Regression runner** (`sim/hardh264/regress.py`, or extend `run.py`):
- the corpus and synthetic set, all QPs 0–51 in a sensible subset per run,
  plus P-frame sequences once they exist;
- a hard failure on any non-conformance;
- a quick mode (minutes) for every change, and a full mode that the user
  starts.
It must work for both the old core and the new one (same `tb` CLI, or a
small adapter).

T2. **Protocol checker modules** (Verilog, bound in simulation only, `ifdef
    SIM`):
- valid/ready rules: data stable while valid and not ready, no valid
  dropped without a transfer;
- one writer per shared port;
- a bounded-liveness counter (each MB finishes within N cycles).
These are used by every new block bench.

T3. **Formal:**
- pin SymbiYosys and an SMT solver (Debian `yices2` or `z3`) in `pynq/`
  (`debs.txt` / `install.sh`, the way the other tools are pinned; no
  containers);
- prove a toy property end to end;
- then prove the scheduler and arbiters once they exist (from step 6/7).

The stress harness exists (`stress.py`). Its goal of ≥ 10M MBs per change
is unticked by user decision (short runs). Don't run 10M without asking.

### Track A: architecture (step 3; gates the RTL tracks)

A1. **Measure** where the old core's ~825 CLK2/MB go, per stage. Use a
    Verilator build with counters, or the GHDL VCD on a CIF frame.

A2. **Write `docs/h264-core.md`**, following the phase file's design
    decisions:
- the pipeline stages and buffers;
- the cycle budget per MB for I4x4, I16x16, P16x16 and P_Skip, against
  **408 cycles/MB at 100 MHz** (target ≤ 370 worst case up to
  1,100 bits/MB);
- the interfaces: pixel input in MB order (with the NEWLINE rule above),
  the reference-store burst interface, NAL out, per-frame control (QP, IDR
  flag, `frame_num`, `idr_pic_id`);
- a resource estimate against PLAN.md §9.

A3. **A Python cycle model** that checks the budget before any RTL.

**Show the user** the A2 document before starting Track R. Design
decisions not already in the phase file or PLAN.md are the user's to make.

### Track R: new core RTL (steps 4–6, after A2)

Each block gets a Python reference model first, then the Verilog, then a
cocotb bench against the model, including handshake/protocol tests (T2).

R1. **Bitstream layer** (step 4):
- the slice-header writer for I/IDR and P slices;
- the macroblock-layer writer: `mb_skip_run`, `mb_type` (I4x4,
  I16x16 with its mode/CBP encoding, P_L0_16x16, intra in P with offset
  5), `coded_block_pattern` `me(v)`, `mb_qp_delta`, `mvd_l0`;
- CAVLC for Intra16x16DCLevel (16 coefficients, nC of block 0) and AC
  blocks (15 coefficients), reusing the fork's `h264cavlc` and
  `cavlc_model.py`;
- `h264hdr.py` updated (`num_ref_frames = 1`, deblocking control).
Check: ffmpeg parses hand-built streams with no errors.

R2. **4-wide transform loop** (step 5), in parallel with R1:
- forward 4×4 integer transform, quantiser and dequantiser with QPy/QPc,
  inverse transform, reconstruction;
- the luma DC Hadamard and the 2×2 chroma DC, with **explicitly
  arbitrated** access to the shared quantiser (HH-2/HH-8 lessons);
- tests against Python models of the standard's formulas (8.5.6–8.5.12)
  at all QPs, with extreme coefficients.

R3. **Intra prediction and mode decision** (step 6, after R2's
    interfaces):
- I4x4 V/H/DC on the new loop;
- I16x16 V/H/DC/plane;
- chroma DC/H/V/plane;
- the I4x4/I16x16 decision (SATD or SAD + λ·bits).
The 6 diagonal I4x4 modes are a stretch goal.

R4. **Integration: a new intra core** (scheduler with valid/ready
    everywhere, plus the T2 checkers), a Verilator bench with the same CLI
    as `tb.cpp`, and the T1 regression.
**Milestone:** the new intra core is conformant on the corpus and fits the
cycle budget for intra frames. Compare quality and bits with the old core
(`*_6b` runs).

### Track P: P frames (step 7, after R4; the largest and riskiest)

P1. **Reference store:**
- the interface and a memory model (DDR in Phase 7);
- reconstruction write;
- a 3-MB-row reference window cache (48 lines × 1920, ~23 BRAM36).

P2. **MV predictor exactly per the standard:**
- the median of A/B/C with the availability rules;
- the 16×16 special cases;
- the **P_Skip derivation**.
Write the Python model first and check it against ffmpeg on hand-built
streams. MVD coding and skip depend on it.

P3. **Integer ME:**
- the candidate set (zero, median, the left/top/top-right MVs, the
  co-located MV) plus a ±2 refinement;
- a 64-PE SAD unit;
- MV range ±32 × ±16;
- **even MVs first**, so no chroma interpolation is needed.

P4. **Mode decision:**
- P_16x16 with residual;
- P_Skip when the skip MV gives an all-zero residual;
- intra in P when that is cheaper.
Then odd MVs with bilinear chroma motion compensation.

P5. **Conformance over long sequences:** 300 frames, IDR every 10, every
    frame equal to the decoder's output. Start with short sequences (a
    20-frame smoke run) and keep the long ones for milestones.

### Track Z: closure and evaluation (steps 8–9)

Z1. **Throughput:** ≤ 370 cycles/MB worst case up to 1,100 bits/MB on the
    corpus; plot cycles/MB against bits/MB. If CAVLC limits throughput, run
    it at the full clock or split luma and chroma into two engines.

Z2. **Timing and resources:**
- Fmax ≥ 100 MHz on the XC7Z020-1 (adapt `rtl/h264/eval/pnr.sh`; one P&R
  at a time; no seed sweeps);
- ≤ ~50 % LUTs (≈ 26k), with BRAM and DSP reported;
- note whether mode A + mode B still fit together (PLAN.md §9).

Z3. **Evaluation:**
- PSNR/SSIM against bitrate vs x264 Baseline (all-intra and IDR-10);
- bits per frame for I and P frames;
- the share of P_Skip MBs on static content.
Write `docs/phases/06b-results.md`. Then update PLAN.md §3 and the Phase 7
checklist (deblocking off, single core, reference store). PLAN.md changes
that alter a decision are the user's call.

## Dependency summary

```
T1, T2, T3 (now, small) ───────────────┐
A1 → A2 → A3 ── user reviews A2 ───────┤
                 R1 ─┐                 │
                 R2 → R3 → R4 (milestone: new intra core) → P1, P2 → P3 → P4 → P5 → Z1, Z2 → Z3
```

R1 and R2 can run in parallel (different files); so can P1 and P2.

## Working rules

- Each subagent commits its own finished task: only files it changed,
  with a what-and-why message ending with the attribution line. Fork
  changes are one commit per topic in the fork, plus a main-repo
  submodule bump. No pushes without the user.
- Before a subagent reports done:
  - its bench must fail on a deliberately broken variant where that makes
    sense;
  - its results must come with numbers (cycles/MB, conformance counts,
    resources);
  - `sim/hardh264/bugs/repro.sh` must still pass if it touched the fork or
    the shared harness.
- Keep the user informed with short status lines between steps. Bring them
  decisions that are theirs (architecture document approval, anything
  that changes PLAN.md, runs over ~1 hour, pushes).
- At the end, summarise per track: what is done and verified, what is only
  simulated, and the measured numbers against the exit criteria in the
  phase file.
