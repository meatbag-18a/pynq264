# Area tools for the HDMI/capture designs

- `cap_area.sh [top] [srcdir]` (`EXTRA=` more sources; `cap_modea_top.v` = the mode A capture design, DEBUG=0): yosys area of an `rtl/hdmi` top (default `hdmi_capture_top`), flat and
  per module (`KEEP` = modules kept as hierarchy), optionally nextpnr pack-only + `rtl/h264/eval/lut_sites.py`
  (`PACK=1`); `srcdir` may be a scratch copy of the tree. Outputs in `build/cap_area/<top>/`.
  `cap_area.py` turns the per-module `stat -json` into per-instance totals. Results: docs/phases/07-capture-area.md.
