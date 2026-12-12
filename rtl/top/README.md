# rtl/top

- `mode_a_draft_top.v`: hdmi_capture_top plus the mode A core `h264_core` on
  its own 71.67 MHz MMCM clock, for area only (not the final integration).
  `pynq_z1_mode_a_draft.xdc` adds its two extra pins to
  `constraints/pynq_z1_hdmi.xdc`.
- Rerun the area measurement (synth + nextpnr `--pack-only` with the `.orig`,
  fork and fork `carry-di-bypass=fit` binaries; results in
  `build/mode_a_draft/summary.txt`, figures in docs/phases/07-results.md):

      source pynq/env.sh && rtl/top/area.sh
