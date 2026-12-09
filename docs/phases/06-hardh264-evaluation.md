# Phase 6: hardh264 evaluation (simulation first)

**Goal:** find out, before committing hardware work, whether hardh264
(Zexia, BSD-style, VHDL, Baseline/CAVLC, 2008) can deliver **1080p30 at
very high quality within ≤ 240 Mb/s** on the XC7Z020-1, and what has to be
improved. **This is the key go/no-go for the main recording path.**

**Depends on:** Phase 0 toolchain only: GHDL, yosys + ghdl plugin,
openXC7. It can run in parallel with Phases 1–5.
**Status:** in progress. Interim results in [06-results.md](06-results.md):
hardh264 turned out to be **intra-only** (no inter prediction released);
Phase 6b extends it.

## Steps
- [x] Vendor hardh264 unmodified under `vendor/hardh264/`, with provenance
  (source, commit/revision, checksum).
  Now a submodule (fork https://github.com/meatbag-18a/hardh264, pinned at
  upstream `ce5e6c47`); provenance in `vendor/hardh264.md`.
- [x] GHDL testbench: feed YUV 4:2:0 frames from files, write the Annex B
  bitstream out (`sim/hardh264/h264enc_tb.vhd`; plus a cycle-exact
  Verilator model of the synthesised netlist, `sim/hardh264/verilator/`).
- [ ] Test corpus (1080p, short clips): desktop/text, game footage,
  film/camera, VHS-style noisy material. (Film, game, VHS-style and
  synthetic done, under `build/corpus/`; desktop/text still needs a screen
  capture.)
- [x] Conformance: decode every output with ffmpeg, with no errors or
  warnings, and check that the decoder's reconstruction matches the
  encoder's own reconstruction (`sim/hardh264/run.py`; bit-exact).
- [ ] Measure:
  - PSNR/SSIM/VMAF versus bitrate, compared with x264
    `-profile baseline` at the same bitrates;
  - the **highest bitrate CAVLC sustains** at low QP in 1080p30. Whatever
    it reaches up to 240 Mb/s is accepted as the ceiling and the default;
  - motion search range, sub-pixel support, deblocking (present or not),
    intra modes actually used;
  - input format (raster vs macroblock order) and the interface timing.
- [x] Synthesis: GHDL → yosys → nextpnr-xilinx for xc7z020-1. Report
  resources (LUT/FF/BRAM/DSP) and Fmax; check 1 pixel/clock at ≥ 65 MHz.
  (Fmax 116 MHz, but ~860–1,400 CLK2/MB: one core does not reach 1080p30.)
- [ ] Write `docs/phases/06-results.md`: the numbers above, plus the list
  of improvements needed (search range, intra modes, CAVLC throughput,
  macroblock-level QP input, deblocking) and an effort estimate for each.

## Exit criteria
- A written evaluation with a decision:
  - **go**, as is or with a defined list of improvements; or
  - **no-go**: then choose between extending hardh264 heavily and writing a
    new Baseline encoder informed by it, and update PLAN.md.
