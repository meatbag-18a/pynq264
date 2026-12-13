# rtl/top

- `mode_a_top.v`: **the mode A top** (functional integration, simulated, not timing-closed,
  not on the board): `hdmi_rx_board` (`DEBUG=0`, `STATUS_GP0=1`, `MSYS_CORE=1`,
  `CAPTURE=2`: the PS7 and the capture engine outside) + `ps7_mode_a` (rtl/ps7: PS7 with
  M_AXI_GP0, S_AXI_HP0-3, IRQF2P[1:0]; GP0 split; audio capture engine) + `fe_video`
  (rtl/fe: tap -> YCbCr 4:2:0 -> MB-tiled input frames in DDR) + `enc_top` (rtl/enc:
  `h264_core`, feeder, reference store, NAL ring, registers at 0x43C10000). Boundary
  between the two halves: docs/frontend-interface.md; registers, HP ports and DDR map:
  docs/encoder-interface.md. `pynq_z1_mode_a.xdc`: no pin beyond
  `constraints/pynq_z1_hdmi.xdc`. Benches: `sim/enc/run.py` (`pl`: the two halves together,
  video on the tap -> NAL ring), `sim/fe/run.py`. Synthesis and pack (not run yet):

      source pynq/env.sh && TOP=mode_a_top rtl/top/area.sh

- `mode_a_draft_top.v`: hdmi_capture_top's `hdmi_rx_board` with `DEBUG=0` (no
  JTAG status, statistics or Gate A; docs/capture-interface.md) plus the mode A
  core `h264_core` on 71.67 MHz from the board's `msys` MMCM (`MSYS_CORE=1`:
  VCO 1075 MHz, 200.0 MHz for the IDELAYCTRL, 71.67 MHz for the core), and a kept
  register sink on the video tap standing in for the colour converter. For area
  only (not the final integration).
  `pynq_z1_mode_a_draft.xdc` adds its two extra pins to
  `constraints/pynq_z1_hdmi.xdc`.
  Parameters: `STATUS_GP0` (default 1: the bring-up status words in the capture
  engine's GP0 registers, docs/capture-interface.md "HDMI_ST") and `FE_STANDIN`
  (default 0).
- `fe_standin.v` (`FE_STANDIN = 1`): an **area stand-in** for the Phase 7 front end
  that the draft lacks: colour converter (9 DSP48E1, one RAMB18), input-frame writer
  (two dual-clock RAMB36 FIFOs), MB feeder, the AXI masters, NAL writer and
  encoder registers, in the clock domains planned for them, between the video tap
  and the core's ports; plus an allowance filler (`PAD`). Sketches with the size and
  shape of the real blocks, not functional and not verified against anything:
  docs/phases/07-results.md "A5". Smoke bench: `sim/top/run.py`.
- `blk_syn.sh TOP TAG ["chparam args"]`: per-block yosys cell counts (no nextpnr)
  of the stand-in's modules, the status path and the encoder half's blocks, e.g.
  `rtl/top/blk_syn.sh fe_standin fe`, `rtl/top/blk_syn.sh enc_top enc_top` (`h264_core` as a
  black box: `rtl/enc/syn/h264_core_bb.v`, a copy of its port list).
- Rerun the area measurement (synth + nextpnr `--pack-only` with the `.orig`,
  fork and fork `carry-di-bypass=fit` binaries; results in
  `build/mode_a_draft/summary.txt`, figures in docs/phases/07-results.md):

      source pynq/env.sh && rtl/top/area.sh

  With the front-end stand-in (its own output directory):

      FE_STANDIN=1 OUT=build/mode_a_fe1 rtl/top/area.sh
