# rtl/top

- `mode_a_draft_top.v`: hdmi_capture_top's `hdmi_rx_board` with `DEBUG=0` (no
  JTAG status, statistics or Gate A; docs/capture-interface.md) plus the mode A
  core `h264_core` on 71.67 MHz from the board's `msys` MMCM (`MSYS_CORE=1`:
  VCO 1075 MHz, 200.0 MHz for the IDELAYCTRL, 71.67 MHz for the core), and a kept
  register sink on the video tap standing in for the colour converter. For area
  only (not the final integration).
  `pynq_z1_mode_a_draft.xdc` adds its two extra pins to
  `constraints/pynq_z1_hdmi.xdc`.
- Rerun the area measurement (synth + nextpnr `--pack-only` with the `.orig`,
  fork and fork `carry-di-bypass=fit` binaries; results in
  `build/mode_a_draft/summary.txt`, figures in docs/phases/07-results.md):

      source pynq/env.sh && rtl/top/area.sh
