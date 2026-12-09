# Phase 6: hardh264 evaluation (simulation first)

**Goal:** find out, before committing hardware work, whether hardh264
(Zexia, BSD-style, VHDL, Baseline/CAVLC, 2008) can deliver **1080p30 at
very high quality within ≤ 240 Mb/s** on the XC7Z020-1, and what has to be
improved. **This is the key go/no-go for the main recording path.**

**Depends on:** Phase 0 toolchain only: GHDL, yosys + ghdl plugin,
openXC7. It can run in parallel with Phases 1–5.
**Status:** not started.

## Steps
- [ ] Vendor hardh264 unmodified under `vendor/hardh264/`, with provenance
  (source, commit/revision, checksum).
- [ ] GHDL testbench: feed YUV 4:2:0 frames from files, write the Annex B
  bitstream out.
- [ ] Test corpus (1080p, short clips): desktop/text, game footage,
  film/camera, VHS-style noisy material.
- [ ] Conformance: decode every output with ffmpeg, with no errors or
  warnings, and check that the decoder's reconstruction matches the
  encoder's own reconstruction.
- [ ] Measure:
  - PSNR/SSIM/VMAF versus bitrate, compared with x264
    `-profile baseline` at the same bitrates;
  - the **highest bitrate CAVLC sustains** at low QP in 1080p30. Whatever
    it reaches up to 240 Mb/s is accepted as the ceiling and the default;
  - motion search range, sub-pixel support, deblocking (present or not),
    intra modes actually used;
  - input format (raster vs macroblock order) and the interface timing.
- [ ] Synthesis: GHDL → yosys → nextpnr-xilinx for xc7z020-1. Report
  resources (LUT/FF/BRAM/DSP) and Fmax; check 1 pixel/clock at ≥ 65 MHz.
- [ ] Write `docs/phases/06-results.md`: the numbers above, plus the list
  of improvements needed (search range, intra modes, CAVLC throughput,
  macroblock-level QP input, deblocking) and an effort estimate for each.

## Exit criteria
- A written evaluation with a decision:
  - **go**, as is or with a defined list of improvements; or
  - **no-go**: then choose between extending hardh264 heavily and writing a
    new Baseline encoder informed by it, and update PLAN.md.
