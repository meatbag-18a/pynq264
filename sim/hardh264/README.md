# hardh264 simulation and evaluation (Phase 6)

| File | What |
|---|---|
| `build.sh` | Imports the hardh264 VHDL from the `vendor/hardh264` submodule into yosys (`rtl/h264/import_hardh264.sh`), writes the netlist of `rtl/h264/h264_intra_core.v`, builds the Verilator model (`build/h264/vl/tb`) and the GHDL library (`build/h264/ghdl/`) |
| `h264enc_tb.vhd` | Behavioural GHDL testbench (adapted from upstream `tests/h264topsim.vhd`): raw yuv420p in, Annex B slices + reconstruction out, cycle counts. Slow (~4k CLK2/s) |
| `verilator/tb.cpp` | Cycle-exact C++ equivalent driving the synthesised netlist; ~150× faster. Watchdog reports encoder hangs |
| `h264hdr.py` | SPS/PPS matching hardh264's slice-header assumptions (Baseline, Level 5.1, VUI range/BT.709, cropping) |
| `table.py` | Markdown table from `run.py` results (x264 interpolated at hardh264's bitrates) |
| `bugs/` | Reproducers for `docs/vendor-bugs.md` (`bugs/repro.sh`) |
| `bugs/skeleton_tb.vhd` | GHDL testbench driving the fork's `h264topskeleton` (same feeder as `h264enc_tb.vhd`); used by `repro.sh HH-4` |
| `vcdq.py` | Prints transitions of chosen signals from a GHDL VCD in a time window (`scope.name` for instance signals); for tracing hangs |
| `stress.py` | Randomised stress run of the Verilator model: random sizes, content, per-frame QP 0–51, input gaps/stalls; every frame must finish and be conformant. Failures kept in `build/h264/stress/<run>/fail/` |
| `cocotb/` | Block-level cocotb tests of fork entities under GHDL (`cocotb/run.py [bench]`). `cavlc`: `h264cavlc` vs the independent reference model `cavlc_model.py`: the HH-1 sequence, isolated blocks, randomised back-to-back/gapped stress (`CAVLC_BLOCKS`, `CAVLC_SEED`); `dctransform0`/`dctransform1`: `h264dctransform` with `TOGETHER` 0/1 vs the 2x2 Hadamard model, READYO/burst protocol, two 2x2s in flight, reset (`DCT_SETS`, `DCT_SEED`) |
| `run.py` | Clip → padded YUV → encode at several QPs → SPS/PPS + slices → ffmpeg conformance (decode with no warnings; unfiltered decode == encoder reconstruction) → PSNR/SSIM, bitrate, CLK2/MB; optional x264 Baseline curves |
| `regress.py` | Regression runner: corpus + synthetic sources, QPs 0–51, seeded plan; conformance (no ffmpeg output, decode == reconstruction every frame, tb exit 0, frame counts) is a hard failure. Quick mode (minutes) / full mode (hours). Profiles `old`/`new`, A/B of two models, fault injection. Results in `build/h264/regress/<name>/` |

```bash
source pynq/env.sh
sim/hardh264/build.sh
sim/hardh264/run.py lavfi:testsrc2=size=1920x1080:rate=30 --frames 4 --qp 16,20,24,28 --x264
sim/hardh264/run.py clip.y4m --frames 10 --qp 12,16,20 --x264      # any ffmpeg-readable input
sim/hardh264/cocotb/run.py                   # block-level tests (cocotb + GHDL)
sim/hardh264/stress.py --mbs 10000000         # stress run (~4 h on 2 cores)
```

Outputs go to `build/h264/runs/<name>/` (`results.json`, `hh_qpNN/stream.264`).
Results and findings: `docs/phases/06-results.md`.

## Regression (`regress.py`)

```bash
sim/hardh264/regress.py --quick                  # every change: 54 cases, all 52 QPs, ~2-5 min
sim/hardh264/regress.py --full --plan-only       # full plan + estimate (8 sources x 52 QPs x 10 frames 1080p, ~16 h)
sim/hardh264/regress.py --full                   # start it yourself
sim/hardh264/regress.py --quick --ab build/h264/vl/tb.prev   # A/B: streams, recon, FRAME lines must be equal
sim/hardh264/regress.py --qp 0,51 --clips noisy,csgo --max-cases 2   # subsets (also --only REGEX)
```

- The plan (seeded by `--seed`) and its estimated time (620k CLK2/s,
  900 CLK2/MB, on a free machine) are printed first. Encodes run under
  `nice -n 19`, one at a time unless `-j N`.
- Per case: `tb` exit 0 (3 = watchdog), one FRAME line and one slice per
  frame, header + slices decode with `ffmpeg -v error -xerror` printing
  nothing, and every decoded frame equals the reconstruction byte for byte.
  Failing cases are kept in `fail/<case>/` with `in.yuv`, the outputs and
  `repro.sh`; the exit code is 1.
- `--profile old` (default): intra core, all IDR, recon check decoded with
  `-skip_loop_filter all` (PSNR from the normal decode). `--profile new`:
  header from `h264hdr.py W H --num-ref-frames 1 --deblocking-off` (flags
  to be added with the new core, Phase 6b R1), plain decode,
  `TB_IDR_INTERVAL=10`, 3 frames per quick case, 30 per full case.
  Override with `--hdr-cmd 'CMD {w} {h}'`, `--decode-flags`,
  `--idr-interval`, `--frames`.
- Model interface: the `tb.cpp` CLI; sequence control via the environment
  (`TB_IDR_INTERVAL`, plus `TB_SEED`, `TB_GAP_MAX` via `--gap-max`).
- `--inject-fault byte|recon|hang|dropframe|extra` damages each case's
  result to show the checks fire (every kind must report FAIL).

## Stage profile of the old core (`stage_profile.py`)

Per-stage cycle profile of the hardh264 intra core (Phase 6b, A1). It runs
the GHDL bench with a VCD of only the handshake/FSM signals it needs, then
puts every CLK2 of the frame in a class of the luma predictor's FSM
(working, waiting for its own feedback = the I4x4 loop, chroma hand-off,
READYO stalls from coretransform or xbuffer/CAVLC, row-end and frame-end
drain), profiles the chroma FSM and the other units, and times the I4x4
loop block by block. Results: `docs/phases/06b-results.md`.

```bash
ffmpeg -i build/corpus/crowd_run_1080p50/clip30.y4m -vf crop=320:32:800:524,format=yuv420p \
       -frames:v 1 -f rawvideo /tmp/strip.yuv
nice -n 19 sim/hardh264/stage_profile.py --run /tmp/strip.yuv --size 320x32 --qp 12 --vcd /tmp/strip.vcd
sim/hardh264/stage_profile.py --vcd /tmp/strip.vcd --size 320x32      # re-analyse an existing VCD
```

The GHDL bench runs at ~4k CLK2/s of CPU (~900 CLK2/MB), so keep frames to
a few dozen MBs and at least 2 MB rows (the first row has no top
neighbours). The row-end drain is a fixed cost per row: the script projects
it to 1080p (120 MBs/row) rather than letting a narrow frame overstate it.
