# Phase 9: H.264 quality improvements

**Goal:** close the quality gap that Phase 6 measured between the core and x264 Baseline, and the
quality problems the first board recordings showed.

**Depends on:** Phase 6 (improvement list) and Phase 7 (working hardware path).
**Status:** started (2026-12-15: the board-side fixes below landed during the Phase 7 board runs).

## Already done (2026-12-15, from the first board recordings)
- [x] **IDR QP pumping ("popping")** at low rates: IDRs alternated QP 23 / 51. Cause: the IDR size
  prediction (P slope fitted from one odd frame, ×150 too large) and the frame cap overriding the
  ±4 step limit; plus an IDR counted twice in the in-flight list. Fixed in the pump (2d15f87); host
  matrix all pass; not yet confirmed on the board (07-results "Rate control: IDR pumping fix").
- [x] **Colour range:** full-range RGB from a PC taken as limited (crushed blacks, clipped
  highlights). `in_range=auto|full|limited` override (b2eafb6, b01069f; needs the new bitstream).
- [x] **Quality floor at high rates:** `qp_min` (default 10) is what bounded quality at 100–240 Mb/s
  (QP sat at 10, ~33 Mb/s of the 240 used). Exposed in `tools/boardtest/run.sh --qp-min`.

## Candidate work
- [ ] **Measure on the board first:** record the corpus through the real hardware
  (`tools/boardtest`) at 20/50/100 Mb/s and compare PSNR/SSIM/VMAF against x264 Baseline at the same
  rates. The pattern tool (`tools/boardtest/pattern.py`) checks levels; add a VMAF step.
- [ ] **The scene-cut guard floor at low rates:** at 20 Mb/s with `delay_ms` auto (500 ms in mode A)
  the guard keeps easy content at QP ≥ ~23 while half the budget goes to padding. A larger `delay_ms`
  lowers the floor (900 ms → ~QP 11, computed); a smarter guard (content history) might too.
- [ ] I/P QP offset and IDR interval: `idr=10` (PLAN fixed parameter) refreshes 3×/s at 30 fps; a
  longer interval or an I/P offset may look calmer at low rates (a PLAN decision).
- [ ] Larger motion search range and/or half-pel refinement (cycle budget: 1080p60 at 71.67 MHz is
  already near full on some frames, Phase 11).
- [ ] More intra 4×4 / 16×16 modes, better mode decision than plain SAD; optional SATD (~1.5k LUT;
  `docs/h264-core.md` D3).
- [ ] Deblocking filter, if missing (low priority at high rates).
- [ ] Macroblock-level adaptive QP from an activity measure in the PL.

## Constraints learned in Phase 7
- Every RTL change in the core costs a host place and route (placement ~30–95 min, route ~20 min)
  and must keep the floorplan (plan D93, `rtl/h264/eval/floorplan/plans.py`), 71.67 MHz routed with
  ~12 % placement margin, and the depth rules (docs/pnr-tips.md §3.2). The device is at ~65 % LUT
  positions; new logic needs room in its block's region.
- Pump-only changes (rate control, settings) need no new bitstream: test them with pumphost's
  scenarios and rc_matrix first, then a board package.

## Exit criteria
- Re-measured PSNR/SSIM/VMAF versus bitrate against x264 on the same corpus, recorded through the
  board, in `docs/phases/09-results.md`.
- Each improvement shows a measurable gain and still meets timing and resources alongside the rest
  of the design.
