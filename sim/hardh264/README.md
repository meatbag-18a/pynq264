# hardh264 simulation and evaluation (Phase 6)

| File | What |
|---|---|
| `build.sh` | Patches the vendored VHDL (`rtl/h264/prepare_src.sh`), imports it into yosys (`rtl/h264/import_hardh264.sh`), writes the netlist of `rtl/h264/h264_intra_core.v`, builds the Verilator model (`build/h264/vl/tb`) and the GHDL library (`build/h264/ghdl/`) |
| `h264enc_tb.vhd` | Behavioural GHDL testbench (adapted from upstream `tests/h264topsim.vhd`): raw yuv420p in, Annex B slices + reconstruction out, cycle counts. Slow (~4k CLK2/s) |
| `verilator/tb.cpp` | Cycle-exact C++ equivalent driving the synthesised netlist; ~150× faster. Watchdog reports encoder hangs |
| `h264hdr.py` | SPS/PPS matching hardh264's slice-header assumptions (Baseline, Level 5.1, VUI range/BT.709, cropping) |
| `table.py` | Markdown table from `run.py` results (x264 interpolated at hardh264's bitrates) |
| `bugs/` | Reproducers for `docs/vendor-bugs.md` (`bugs/repro.sh`) |
| `run.py` | Clip → padded YUV → encode at several QPs → SPS/PPS + slices → ffmpeg conformance (decode with no warnings; unfiltered decode == encoder reconstruction) → PSNR/SSIM, bitrate, CLK2/MB; optional x264 Baseline curves |

```bash
source pynq/env.sh
sim/hardh264/build.sh
sim/hardh264/run.py lavfi:testsrc2=size=1920x1080:rate=30 --frames 4 --qp 16,20,24,28 --x264
sim/hardh264/run.py clip.y4m --frames 10 --qp 12,16,20 --x264      # any ffmpeg-readable input
```

Outputs go to `build/h264/runs/<name>/` (`results.json`, `hh_qpNN/stream.264`).
Results and findings: `docs/phases/06-results.md`.
