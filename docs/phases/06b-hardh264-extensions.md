# Phase 6b: hardh264 extensions (P frames, Intra 16×16, one 1080p30 core, bug fixes)

**Goal:** turn the vendored hardh264 (intra-only, 3 intra modes, ~860
CLK2/MB, with upstream bugs; see [06-results.md](06-results.md) and
[../vendor-bugs.md](../vendor-bugs.md)) into the mode A encoder:
- **P frames** with simple motion estimation: the equivalent of the
  held-back hardh264 inter component, with a somewhat larger search;
- **Intra 16×16** and the matching chroma modes;
- **one core that encodes 1080p30 by itself**, one slice per frame, that
  fits and closes timing at a clock fast enough for **1080p60** (the
  earlier "up to ~50 % of the LUTs" and the fixed 100 MHz are relaxed:
  user, 2026-12-11; see step 8);
- **all upstream bugs fixed, and no deadlock possible.**

Still simulation first: everything is verified in Verilator/GHDL against
ffmpeg before Phase 7 puts it on the board.

**Depends on:** Phase 6 (toolchain flow, test harness, findings).
**Status:** in progress. Step 2 done (HH-1/2/3/6 fixed, plus HH-7 and
HH-8 found and fixed; 1080p corpus 40/40 conformant, no hangs). Step 3
done: [../h264-core.md](../h264-core.md) approved 2026-12-11 (decisions
in its §8). Steps 4–7 done (R4 intra core, Track P). Steps 8–9: the
parts without P&R are done
([06b-results.md](06b-results.md), "Steps 8–9 (no P&R)"). Open: Fmax and
LUT sites from P&R (yosys says 27.9k logic LUT, over 50 %), the PLAN.md
update (proposed to the user), stress, formal proofs and `repro.sh`. Decided 2026-12-09
(user): extend hardh264, rather than run several slice-parallel
intra-only cores.

## Background: what H.264 Baseline allows

- **Macroblocks are always 16×16.** The largest prediction unit in H.264
  is the whole macroblock:
  - intra: **Intra 16×16** (4 modes: vertical, horizontal, DC, plane), with
    a 4×4 Hadamard transform on the 16 luma DC coefficients;
  - inter: **P_16x16** (one motion vector) and **P_Skip**.

  Bigger blocks (HEVC's 64×64, AV1's 128×128) do not exist in H.264 and a
  decoder could not play them. The "bigger" tool H.264 does have is
  **P_Skip**: a skipped macroblock costs no bits of its own, and a run of
  skipped macroblocks is coded as one number. So static regions of any
  size (desktop backgrounds, letterboxing) are nearly free. With Intra
  16×16 that covers what "16×16 or bigger" asks for.
- **Chroma intra modes:** DC, horizontal, vertical, plane. hardh264 has
  only DC.
- **Intra 4×4:** 9 modes; hardh264 has 3 (V, H, DC). Adding the other six
  is listed as a stretch goal: their gain is mostly on fine diagonal
  detail.
- **Deblocking:** the in-loop filter is mandatory unless the PPS/slice
  header switch it off. Once P frames reference earlier pictures, the
  encoder must either run the same filter or switch it off. **Plan:
  switch it off** (`deblocking_filter_control_present_flag = 1`,
  `disable_deblocking_filter_idc = 1`). At 50–240 Mb/s blocking is rarely
  visible, and the filter is ~5–10k LUTs. It can be added later (Phase 9)
  without changing anything else.

## Design decisions (settled 2026-12-11 in [../h264-core.md](../h264-core.md) §8)

1. **One clock domain, 4 samples per cycle.** The two-clock (CLK/CLK2)
   scheme and the 1-coefficient-per-cycle transform loop are the reason
   for 860 cycles per MB. The new core moves a row of 4 samples (or 4
   coefficients) per cycle through prediction, transform, quantisation and
   reconstruction.
   - Cycle budget: at **100 MHz**, 1080p30 (8,160 MBs) allows **408
     cycles/MB**.
   - Target: **≤ 370 cycles/MB worst case up to 1,100 bits/MB** (240 Mb/s),
     leaving ~10 % margin.
   - Above 240 Mb/s it may slow down: that rate is outside the product
     range.
   - Exit criterion 1080p30, but built with **headroom for 1080p60**
     (D10, user): keep one 100 MHz clock; 75 MHz only as a fallback note.
2. **One slice per frame**, single core: no loss of prediction context
   at slice boundaries, and a simpler stream.
3. **What is reused from hardh264 and what is new.**
   - From the fork (`vendor/hardh264`), as references only: `h264cavlc`
     (HH-1 fixed) and `h264tobytes` stay in the old core; the transform
     and quantiser arithmetic. Reusing them fails the budget at one clock
     (D2, user: 2 × h264cavlc 390, h264tobytes 310–402 cycles/MB at 1,100
     bits/MB).
   - New, in Verilog (CLAUDE.md: VHDL only for vendored code):
     - CAVLC engine (4 coefficients in, **K = 2** levels per cycle, D11)
       and a word-per-cycle packer with emulation prevention;
     - the 4-wide transform/quantise/reconstruct loop;
     - prediction and mode decision;
     - motion estimation;
     - the header/macroblock-layer writer (it outgrows `h264header`);
     - the scheduler/arbiter that replaces the fragile READY wiring.

   The result is a new pipeline informed by hardh264's algorithms.
4. **Motion estimation:** predictive search, not full search.
   - Candidates:
     - zero MV;
     - the median predictor;
     - the MVs of the left, top and top-right MBs;
     - the co-located MV of the previous frame.
   - Then a ±2-pel refinement around the best candidate (~25 points),
     evaluated by a 64-PE SAD unit (4 rows per cycle, so 4 cycles per
     16×16 candidate).
   - **MV range ±32 horizontal, ±16 vertical (integer pel)**, held in a
     reference window cache of 3 MB rows (48 lines × 1920, ~23 BRAM36).
   - Compared with hardh264's held-back `h264interz` (2-bit MVs, i.e. ±1–2
     pel), this is a moderate extension. Larger motion falls back to intra
     coding.
   - Sub-pel:
     - **first, even integer MVs only**, so chroma MVs stay integer and no
       interpolation is needed;
     - then odd integer MVs with bilinear chroma interpolation;
     - half/quarter-pel luma (6-tap filter) is a stretch goal.

   At 240 Mb/s, P_Skip, zero-residual blocks and plain integer MVs bring
   most of the gain.
5. **Reference frame:** one (`num_ref_frames = 1`), stored externally
   (DDR in Phase 7, a memory model in simulation) behind a simple burst
   read/write interface.
   - Traffic: ~3.1 MB/frame reconstruction write plus ~3.1–4.7 MB/frame
     reference read, about 0.2–0.25 GB/s at 30 fps.
   - That's within PLAN.md §9's budget.
6. **Input via DDR** (D8, user; changes PLAN.md §3): the colour
   converter writes each encoded frame MB-tiled to DDR and the core reads
   it in MB order (valid/ready) at its own pace; no 16-line BRAM buffer
   and no NEWLINE (that rule belongs to the old core's feeder).
7. **IDR interval** comes from the PS per frame (default 10, as in PLAN.md).
   P slices: `frame_num` increments mod 16, with no reordering and no
   memory-management commands.
8. **No deadlock, by construction and by checking:**
   - every stage-to-stage interface is valid/ready, and every shared
     resource has an explicit arbiter that grants a whole transaction;
   - no stage assumes a fixed latency of another stage;
   - always-on simulation assertions for every handshake;
   - bounded-liveness checks (each MB finishes within N cycles);
   - formal proofs (SymbiYosys/yosys-smtbmc, with an SMT solver pinned in
     `pynq/`) on the scheduler and arbiters;
   - long randomised stress runs with random output back-pressure.

   As a safety net, never as the fix, a hardware watchdog aborts a frame
   that stops making progress, resets the encoder, reports the frame as
   dropped and restarts with an IDR. Passthrough is never affected
   (CLAUDE.md).

## Steps

### 1. Test infrastructure (≈ 1 week)
- [x] Regression runner over the corpus (`build/corpus/`) and the synthetic
  set, all QPs 0–51, with conformance (decoder == reconstruction, every
  frame, P frames included) as a hard failure.
  - `sim/hardh264/regress.py` (9b4e457): `--quick` (54 cases, all 52 QPs
    over the 8 `*_6b` sources at small sizes + two 1080p extremes) and
    `--full` (8 × 52 × 10 frames at 1080p, ~15.7 h on a free machine;
    user-started only). `--ab OTHER_TB` compares streams, recon and
    `FRAME` lines. Profiles `old` (skip_loop_filter decode) and `new`
    (plain decode, IDR interval via `TB_IDR_INTERVAL`).
  - Old core, quick mode: **54/54 pass** (763 s on a loaded VM).
    Injected faults (stream byte, recon, hang, dropped/extra frame, A/B
    drift) are all reported as FAIL.
  - Still to do for P frames: `h264hdr.py --num-ref-frames 1
    --deblocking-off` (R1) and `TB_IDR_INTERVAL` in the new core's bench.
- [ ] Stress mode in the Verilator bench (`sim/hardh264/stress.py`,
  `tb.cpp` `TB_GAP_MAX`/`TB_QP_RANDOM`; for the current core output
  back-pressure does not apply, since it has no output handshake):
  - random content (noise, edges, flat areas);
  - random output back-pressure;
  - random input gaps;
  - frame-level watchdog;
  - goal: ≥ 10 million MBs per change.
- [x] Protocol checker modules (bound in simulation): valid/ready rules,
  no shared-port collisions.
  - `rtl/h264/sim/`: `vr_check`, `port_owner_check` (one writer, optional
    arbiter-grant rules), `liveness_check` (start/done latency ≤ N,
    progress while busy). Simulation only (`ifdef SIM`); Icarus has no
    `bind`, so instantiate them under `ifdef SIM`.
  - Bench `sim/h264/run.py checkers`: 17/17 pass, including 10k-transfer
    clean runs and a broken producer per rule, each flagged on the
    exact edge.
- [ ] cocotb environment for block-level tests (CLAUDE.md: every RTL block
  gets a cocotb testbench). Started: `sim/hardh264/cocotb/run.py` (GHDL,
  cocotb 2.1.0 from `pynq/`), first bench `cavlc`.
- [x] Pin an SMT solver (e.g. Debian `yices2` or `z3`) and SymbiYosys in
  `pynq/`; prove a toy property end to end. Debian `z3` 4.13.3 (trixie has
  no yices2) and `sby` v0.71 (submodule `pynq/src/sby`); `formal/toy`
  proves a round-robin arbiter by k-induction and catches a broken variant.
  Run with `formal/run.sh` (`formal/README.md`).

### 2. Upstream bug fixes on the current core (≈ 1–2 weeks)
These give a correct intra-only baseline to compare against and lock the
fixes in with tests before the rework.
- [x] **HH-1** CAVLC run_before overwrite. Fixed with a third buffer bank
  rather than a stall, so handshake timing and cycle counts stay identical
  to upstream (fork, `h264cavlc`). `repro.sh HH-1` ok. Randomised CAVLC
  unit stress against an independent model (`sim/hardh264/cocotb/`): it
  catches HH-1 on the old RTL; the fixed RTL passes 3 × 150k blocks.
- [x] **HH-2** deadlock. The root cause is not the arbitration: the
  simulation feeders (inherited from upstream `h264topsim`) fed the next
  row's chroma before `NEWLINE`. `NEWLINE` then aborted that MB and left a
  stale 2x2 DC in `dctransform`, whose shared counter later fired a burst
  without `READYO`. The fix is in both feeders, plus `dctransform` reset
  at `NEWLINE`. **Phase 7's feeder must not feed a row's chroma before
  its `NEWLINE`.** `repro.sh HH-2` ok; CIF noise `alls=20` and `alls=60`,
  QP 0–51: all finish and are conformant. See `docs/vendor-bugs.md`.
- [x] **HH-3** chroma QP mapping (Table 8-15) in quantise/dequantise/DC
  paths (fork: `CHROMA`/`CHROMAO` ports; glue tags `coretransform`
  blocks). `repro.sh HH-3` ok; QP 30–51 conformant.
- [x] **HH-7** (new) the (de)quantiser's scale step had no QP 48–51 case,
  so luma was wrong at QP ≥ 48. Fixed on the fork; `repro.sh HH-7` ok.
- [x] **HH-6** fixed on the fork: `h264intra8x8cc` drives `CMODEO` (DC)
  and `XXC` ('0'); the glue takes the header's `CMODE` from it.
- [x] **HH-8** (new) `h264dctransform` shared one counter and one register
  set between input and output (the HH-2 stray-burst mechanism), and its
  `READYI` was two cycles late. Fixed on the fork: separate counters and
  registers, with the same timing; an overrun assertion in simulation.
  cocotb benches `dctransform0`/`dctransform1` pass, and fail on the
  upstream module. Encoder output and cycles unchanged (CIF QP 0–51 A/B).
- [x] **HH-4/HH-5** fixed on the fork as well: `h264topskeleton` has an
  `ALIGN_VALID` input, and `h264topsim` analyses and runs. Both were also
  brought up to date with HH-2/3/6. Each matches the model's output
  (`repro.sh HH-4`, `skeleton_tb.vhd`).
- [x] Toolchain bugs GH-1/2/3: reports ready to file in
  `docs/bug-reports/` (GHDL for GH-1, ghdl-yosys-plugin for GH-2/3).
- [x] Stress run: zero hangs and zero mismatches over the full QP range.
  - 1080p corpus re-run (8 clips × QP 12–28, 10 frames, the Phase 6
    set): **40/40 finish and are conformant**. That includes the former
    hangs (crowd_run QP 12, Minecraft QP 12/16, noise QP 12) and the six
    HH-1 points. Results: `build/h264/runs/*_6b/`.
  - CIF noise at QP 0–51: all conformant.
  - `sim/hardh264/stress.py` (random sizes and content, per-frame QP,
    input gaps and stalls), 2026-12-09:
    - smoke run (seed 99): 20,227 MBs in 202 frames;
    - seed 1: 176,176 MBs in 691 frames, all 52 QPs. Stopped early by
      decision (user) instead of the planned 10M MBs.
    - Together: ~196k MBs, **no hangs, no mismatches**; peak 2,625
      CLK2/MB and 4,797 bits/MB.
    - The same harness flags 24 of 151 jobs as hangs on the pre-fix
      model.

### 3. Architecture specification (≈ 1 week)
- [x] Measure where the current core's ~825 cycles/MB go (per stage; done
  with the GHDL bench, `sim/hardh264/stage_profile.py`). 843 CLK2/MB pure
  pipeline, ~580 of it waiting on the I4x4 feedback loop (44–53 CLK2 per
  block); CAVLC input (1 coeff/cycle) and tobytes (~3 bits/clock) are too
  narrow for one 100 MHz clock: [06b-results.md](06b-results.md) step 3.
- [x] Write `docs/h264-core.md`: proposal reviewed, decisions D1–D12
  recorded in its §8 (2026-12-11).
  Covers:
  - pipeline stages and buffers;
  - cycle budget per MB for I4x4, I16x16, P16x16 and P_Skip;
  - interfaces (pixel input in MB order, reference store, NAL output,
    per-frame control: QP, IDR flag);
  - resource estimate.
- [x] A small Python cycle model of the pipeline to check the budget
  before writing RTL: `sim/h264/cycle_model.py` (old core within 1.3 %
  of measurement; new core ≤ 179 cycles/MB up to 1,700 bits/MB at K = 2;
  1080p60 check), [06b-results.md](06b-results.md).

### 4. Bitstream layer (≈ 2–3 weeks)
- [x] New slice-header writer:
  - I/IDR and P slices;
  - `frame_num`, `idr_pic_id`;
  - `num_ref_idx_active_override_flag = 0`;
  - deblocking disabled;
  - `slice_qp_delta`.
- [x] New macroblock-layer writer:
  - `mb_skip_run`;
  - `mb_type` for I4x4 / I16x16 (which also encodes prediction mode and
    CBP) / P_L0_16x16, and intra MBs in P slices (offset 5);
  - real `coded_block_pattern` (`me(v)`, intra and inter tables);
  - `mb_qp_delta` only where the syntax has it;
  - `mvd_l0` (`se(v)`).
- [x] New Verilog CAVLC, 4 coefficients in, K = 2 levels/cycle, + a
  word-per-cycle packer with EP. Covers Intra16x16DCLevel (16 coeffs, nC
  of block 0) and AC blocks (15 coeffs), skipping empty 4×4 blocks
  according to the CBP.
- [x] SPS/PPS (`h264hdr.py` and later the PS) updated: `num_ref_frames = 1`,
  deblocking control present.
  - Done by R1: Python model `sim/h264/models/bitstream.py` + `recon.py`
    (78d327d): 20 random multi-frame streams (I4x4/I16/P_16x16/P_Skip/
    intra-in-P) decode with no ffmpeg message, every frame equal to
    `recon.py`. `h264hdr.py --num-ref-frames 1 --deblocking-off`; default
    output byte-identical.
  - RTL: `h264_cavlc.v` (8f2dc91; 20k random blocks + corners incl.
    ±2063 at every suffixLength, 0 mismatches), `h264_packer.v` +
    `h264_pack_arb.v` (bb9ed41; ~1 word/cycle, EP byte-exact),
    `h264_slicehdr.v`, `h264_mbwriter.v`, `h264_coef_feed.v` (ddbe9db).
    S3 bench: every slice byte-exact to the model under back-pressure;
    broken variants fail. yosys ~4.7k LUT.
  - R1b (b844ec0, bdd4835): CAVLC token merge (coeff_token/T1 on the first
    level word, total_zeros/runs appended to the last) and an 8-row
    feeder FIFO. S3 measured on model-coded pictures: **123 cycles/MB at
    1,085 bits/MB, 160 at 1,752, 178 at 1,996** (was 152/201/220); +323
    LUT. Cycle model updated to the as-built word scheme: 1080p30 wide
    margin; 1080p60 fits with 8 ME refinement points and one input buffer.
    `run.py s3` 3/3 (incl. `highrate`), broken variants caught.
  - Still open: the full 100k-block CAVLC run (`CAVLC_BLOCKS=100000`), the
    8 KB NAL FIFO, `sim_n_err` on `h264_mbwriter`/`h264_packer`.

### 5. Enlarged transform loop (≈ 3–4 weeks)
- [x] 4-wide forward 4×4 integer transform, quantiser and dequantiser with
  QPy/QPc, inverse transform, reconstruction. `rtl/h264/s2/` (`s2_xform`
  top; 38a1c62): one row per cycle, **L = 15 cycles** (target 14, hard
  limit ~22 for 1080p60). No back-pressure, wavefront order: 102.8
  cycles/MB (I4x4, P), 113.4 (I16). yosys: ~5.9k LUT, 3.1k FF, 8 DSP48
  (~1.9× the spec's estimate; timing before area, D9). Fmax not yet
  measured (no P&R).
- [x] 4×4 luma DC Hadamard (Intra 16×16) and 2×2 chroma DC, with
  explicitly arbitrated access to the shared quantiser: two whole-granted
  transactions per DC (quantise, then dequantise in pass-through).
  Levels clamped to ±2063 (the largest Baseline CAVLC can code; I16 DC at
  QP ≤ 5, chroma DC at QP ≤ 2 can exceed it). Formal proof of the
  arbiter still to do (step 1 / spec §5).
- [x] cocotb tests against Python models of the standard formulas
  (8.5.6–8.5.12), all QPs, random coefficients including extremes.
  `sim/h264/models/xform.py` (2f60db9), cross-checked by ffmpeg decoding
  1,248 one-MB pictures (I4x4, I16, P × QP 0–51). Bench `run.py s2_xform`:
  6/6 pass, ~17k blocks and ~70k level rows, random gaps and
  back-pressure, protocol checkers 0 errors. `s2_broken.py`: five broken
  variants (QP 48–51 scale, unheld grant, credit, slot ownership, DC
  pairing) all fail.

### 6. Intra prediction and mode decision (≈ 3–4 weeks)
- [x] Intra 4×4 (V, H, DC as now), on the new loop: the serial dependency
  between 4×4 blocks dominates the I4x4 cycle count. Budget about 16 ×
  (4 + loop latency) cycles.
  - `rtl/h264/s2/s2_ipred.v` (5064f7f): predictor + wavefront issue
    scheduler; adds 3 cycles, **total L = 18** (limit ~22).
    **159 cycles/MB** (spec ~145 at L = 18): MBs don't overlap at the
    boundary yet (needs two issuing-MB contexts).
- [x] Intra 16×16: vertical, horizontal, DC and plane. **164 cycles/MB**
  (spec 102): `s2_inv` reconstructs the right-column blocks last, so the
  next MB's I16/chroma prediction waits (fix: right column first).
- [x] Chroma: DC, horizontal, vertical, plane.
- [x] Mode decision I4x4 vs I16x16: SATD (Hadamard) or SAD cost plus a
  λ·bits estimate. SAD + λ·bits (D3), on source pixels in S1 (D4):
  `rtl/h264/s1/s1_intra.v`, `s1_sad64.v` (4e22ae0); λ = √(0.85·2^((QP−12)/3)),
  Q4. S1 ~88 cycles/MB.
  - Checks: model `sim/h264/models/intra.py` (6ba0773) decodes exactly in
    ffmpeg on 2,992 MBs (QP 0–51, every mode at edges/corners/interior);
    RTL benches `s2_ipred` 5/5 and `intra` 4/4 (S1 → S2, records and
    costs bit-exact to the model, 42 RTL-built streams decode exactly);
    five broken variants caught (`ipred_broken.py`).
  - yosys: s2_ipred ~3.7k LUT, s1_intra + SAD ~11.3k LUT (~3× the spec's
    estimates; no P&R yet).
  - **R3b** (55e8d60, 040077f, 1125732; tools in `sim/h264/tools/r3b/`):
    S1 one shared prediction generator, **11.3k → 4.9k LUT**, depth 24 → 20,
    decisions bit-identical to before (225 MBs); s2_ipred lets two MBs
    issue at once and `s2_inv` reconstructs the right column first:
    **I4x4 159 → 112.7, I16 164 → 125.6 cycles/MB**, L = 18, S1 ~90.
    Re-verified: `s2_xform`, `s2_ipred` 5/5, `IP_BROKEN_OVL` caught.
- [ ] Stretch: the 6 diagonal Intra 4×4 modes.
- **Milestone R4 (2026-12-11): the new intra core** (`rtl/h264/h264_core.v`,
  7acdd7f … acd7316) is conformant and within budget.
  - `run.py core` 5/5 (byte-exact NALs vs the model, recon exact, aborts).
  - `regress.py --quick --profile new`: 4 × 54/54 by R4 (seeds, gaps,
    back-pressure) + 14/14 random-QP; re-verified on a fresh HEAD build,
    seed 7: 54/54.
  - 1080p frame 0 of 8 sources × QP 12/20/28: 24/24 ffmpeg-exact;
    120–136 cycles/MB (S2-bound) up to ~1,300 bits/MB, 180 at 1,949;
    noise QP 0 (3,188 bits/MB) 224. All under 370; ≤ 204 (60p) up to
    ~1,350 bits/MB.
  - vs the old core at the same QP: camera/noisy +0.55…+1.1 dB for −1…+8 %
    bits; synthetic/game 14–51 % fewer bits. No BD-rate yet (step 9).

### 7. P frames (≈ 6–10 weeks)
- [x] Reference-store interface and memory model; recon write, reference
  read into a 3-MB-row window cache. `p_refwin` + `p_recwr` (d81c0fa;
  aligner area pass d8d7f56: 6.3k → 3.2k LUT, depth unchanged), C++ and
  Python memory models with latency and poison.
- [x] MV predictor exactly per the standard: median of A/B/C with
  availability rules, the 16×16 special cases and the P_Skip derivation.
  Needed for MVD coding and skip. `p_mvpred` (10d77ef): every rule branch
  hit; model `mvpred.py` ffmpeg-checked (582e892).
- [x] Integer ME: candidate set plus ±2 refinement, 64-PE SAD unit, MV range
  ±32 × ±16. First even MVs only. `p_me` (6ad92b7), its own SAD unit
  (orchestrator decision, AB16). ±2 accepted as enough; coarse search is a
  PLAN.md TODO.
- [x] P_16x16 with residual; P_Skip when the skip MV gives an all-zero
  residual; intra-in-P when cheaper; mode decision by cost. `p_pdec`,
  `p_mc`, `p_s1` (68b5d84); in the core 43fec73/823ac24. P pictures
  **123–128 cycles/MB** (CIF and 1080p).
- [ ] Odd integer MVs with bilinear chroma MC. **Does not block the exit**
  (user, 2026-12-11): the exit is met with even integer MVs.
- [x] Conformance over long sequences: **300 frames, IDR every 10, at
  small sizes** (e.g. 352×288, all QPs); 1080p only as short smoke runs
  (user, 2026-12-11). Decoder == reconstruction for every frame.
  300 frames × QP 0/12/22/32/42/51 at small sizes 6/6; 20-frame smoke 4/4;
  `--quick` with P 54/54 (+ gaps/back-pressure/slow memory 54/54); 1080p
  3 frames 2/2. Re-verified on a fresh HEAD build: P quick seed 11 54/54,
  `run.py core` 7/7.
- [ ] Stretch: half/quarter-pel luma.

### 8. Throughput and timing closure (≈ 2–4 weeks)
- [x] ≤ 370 cycles/MB worst case up to 1,100 bits/MB on the whole corpus;
  measure cycles/MB vs bits/MB.
  - 222 frames at 1080p (77 I, 145 P) over the 4 corpus clips, the 4
    synthetic sources and a static picture.
  - The worst at ≤ 1,100 bits/MB is 135.1 cycles/MB (P: 130.4). The
    worst overall is 206.7, at 2,725 bits/MB.
  - ≤ 204 (60p) holds up to ~2,400 bits/MB.
  - P pictures cost the same cycles as I pictures at equal bits/MB.
  - Details: 06b-results.md, "Steps 8–9 (no P&R)".
- [ ] Fmax sufficient for **1080p60** on the XC7Z020-1 with nextpnr-xilinx
  (user, 2026-12-11; was "≥ 100 MHz"). **Target (user, 2026-12-11):**
  the **group-average** clock for 1080p60 plus ~10 % margin: 489,600 MB/s ×
  the average cycles/MB over an IDR group at 240 Mb/s (≈ 63–66 MHz floor
  with the measured ~129 cycles/MB P and 135–180 I), so **≈ 72 MHz**. The core may average over the group through the DDR input
  buffers (≥ 2); overruns are handled by a defined frame drop (Phase 7).
  Recompute from measured cycles whenever the RTL changes. The stricter
  per-frame target (every frame in 1/60 s: ≈ 91 MHz with I frames at ~185
  cycles/MB) is the longer-term goal, with the work items on the PLAN.md
  TODO list ("Later TODOs (timing)").
  (`rtl/h264/eval/pnr.sh` adapted).
  - **Open.** First P&R attempt (2026-12-11): flat synthesis and packing
    done (`TOP=core rtl/h264/eval/pnr.sh`). Placement was stopped by the
    user's decision at nextpnr's "93 %" LUT report, so Fmax is not
    measured yet. Details: 06b-results.md, "Step 8: first P&R attempt".
  - yosys depth proxy: `s2_xform` 48 (the `s2_quant` shift/clamp
    stage), every other block ≤ 21. This is the first place to look.
- [ ] ≤ ~50 % LUTs (≈ 26k), BRAM and DSP use reported. Note whether
  mode A + mode B still fit together (PLAN.md §9); otherwise the
  two-bitstream fallback applies.
  - **2026-12-11 (user): the 50 % target is relaxed.** The goal is that
    the core fits and closes timing; resources are still reported. Mode A
    + mode B: two bitstreams, mode B parked (PLAN.md §9, §13).
  - **Open, and over the limit in yosys.** Per-block `synth_xilinx`
    (the whole-core flat run's memory precondition did not hold):
    - 27,904 logic LUT (52.5 %) + 3,012 LUT-eq of LUT-RAM/SRL;
    - 20,625 FF, 48 BRAM36, 25 DSP.
  - nextpnr packed (2026-12-11): 49,968 `SLICE_LUTX` cells, reported as
    93 %. That is a cell count against 6LUT sites; 16,575 of the cells are
    LUT1 the packer added for CARRY4 inputs, 11,313 of them on 5LUT
    halves. Measured in LUT sites, the core takes at most 35,720 (67 %),
    still over 50 %. 48 BRAM36 (34 %), 25 DSP (11 %), 21,339 FF (20 %).
  - Area options A1 / A2 applied (user decisions 2026-12-11; A3–A6
    declined), per-block yosys: A1 −1,402 LUT-eq for +7.5 BRAM36,
    cycles unchanged; `s1_intra`'s I4x4 decision recurrence (P&R family
    2) taken off the loop at the same time (+256 LUT, depth 21 → 17).
    Details: 06b-results.md, "Area reductions A1 / A2".
    The tool fixes T1/T2 (not applied) are in 06b-results.md, "Step 8:
    first P&R attempt".
  - **Mode A + B: not in one bitstream, so the two-bitstream fallback
    applies.**
  - Area options with their costs are in 06b-results.md; the user
    decides.
- [x] If CAVLC limits throughput: K = 4 levels/cycle (model: 152 vs 155
  cycles/MB at 1,100 bits/MB, so unlikely to be needed). **Not needed:**
  S2, not CAVLC, sets the pace up to ~1,100 bits/MB (≤ 135 cycles/MB).

### 9. Evaluation (≈ 1 week)
- [x] Re-run the corpus:
  - PSNR/SSIM (and VMAF if added) versus bitrate, against x264 Baseline
    (all-intra and IDR-10);
  - bits per frame at fixed QP for I and P frames;
  - share of P_Skip MBs on static content.

  Done at the reduced size set for this step (user, 2026-12-11):
  crowd_run, old_town and minecraft at 1080p, QP 20/26/32/38; IDR-10 on
  10 frames, all-intra on 3; no VMAF. Results:
  - BD-rate (PSNR-Y) vs x264 Baseline: **IDR-10 +101 %** with x264's
    deblocking on, +95 % with it off; **all-intra +12 % / +14 %**;
  - P/I frame size 0.29–0.86;
  - static picture **97.7 % P_Skip**, desktop-like testsrc2 88 %.
- [ ] Write `docs/phases/06b-results.md`; update PLAN.md §3 and the Phase 7
  checklist (deblocking off, single core, reference store).
  - 06b-results.md is written.
  - The PLAN.md §3 / Phase 7 change is drafted for the user as a
    proposed diff; PLAN.md changes go through the user. Not applied
    yet.

## Exit criteria
- One core encodes 1080p30 in simulation at ≤ 370 cycles/MB, and its
  cycles/MB at 1080p60 / 240 Mb/s fit the clock it closes timing at
  (1080p60 capable; user 2026-12-11),
  one slice per frame, IDR every 10, P frames with P_Skip/P_16x16 (even
  integer MVs suffice) and Intra 4×4/16×16.
- Every stream in the regression decodes in ffmpeg with no warnings, and
  the decoder output equals the encoder reconstruction for every frame.
  Long sequences (300 frames, IDR 10) at small sizes; 1080p as short
  smoke runs.
- All `repro.sh` cases report ok. (No longer exit criteria, PLAN.md TODO
  list, user 2026-12-11: the ≥ 10⁸-macroblock randomised stress run and the
  formal proofs of the scheduler/arbiters.)
- Synthesis + place-and-route for the XC7Z020-1 that fits the device and
  closes timing at a clock sufficient for 1080p60 (step 8: the
  group-average target with ~10 % margin, ≈ 72 MHz with today's cycles; the fixed 100 MHz and the "≤ ~50 % of the LUTs" target
  are relaxed, user 2026-12-11).
- Quality versus x264 Baseline recorded on the corpus.

**Rough total: 20–30 weeks of focused work.** Steps 2 and 3 can overlap;
step 7 is the largest and riskiest.
