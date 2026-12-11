# Phase 9: H.264 quality improvements

**Goal:** close the quality gap that Phase 6 measured between hardh264 and
x264 Baseline, using the improvements chosen there.

**Depends on:** Phase 6 (improvement list) and Phase 7 (working hardware
path).
**Status:** not started.

## Candidate work (final list comes from `06-results.md`)
- [ ] Larger motion search range and/or half-pel refinement.
- [ ] More intra 4×4 / 16×16 modes, with a better mode decision than
  plain SAD.
- [ ] Deblocking filter, if hardh264 lacks one. At high bitrates it matters
  little, so it is lower priority.
- [ ] *Optional (nice to have):* SATD (Hadamard-transformed differences)
  instead of SAD in the mode decision, at least for I16x16 vs I4x4
  (~1.5k LUT; `docs/h264-core.md` D3). Measure against x264.
- [ ] Macroblock-level adaptive QP, using an activity measure in the PL.
- [ ] Rate-control refinements: smoother CBR, better QP prediction on scene
  changes.

## Exit criteria
- Re-measured PSNR/SSIM/VMAF versus bitrate against x264 on the same
  corpus, recorded in `docs/phases/09-results.md`.
- Each improvement shows a measurable gain and still meets timing and
  resources alongside the rest of the design.
