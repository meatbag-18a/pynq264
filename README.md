# Pynq264

Pynq264 is a 1080p60 HDMI passthrough and H.264 video capture bitstream designed for a **PYNQ-Z1** (Zynq XC7Z020) FPGA development board. Features include:

- **1080p60 HDMI passthrough**, bit-exact, audio included.
- **Two capture modes**, streamed over Gigabit Ethernet:
  - **Mode A:** H.264 (our extended hardh264 core) at **1080p60** (or
    1080p30), CBR up to 240 Mb/s, sent as MPEG-TS over UDP.
  - **Mode B:** JPEG-LS, lossless or near-lossless (each sample within
    ±1–2).
- **`mirrorctl`** on the PC controls the board and records, either a
  bit-exact copy or an x265/FFV1 encode.
- Built with open-source tools only (openXC7). No Linux on the board.

**Status:** mode A works end to end on the board: release
[v0.2](releases/v0.2/README.md) (2026-12-17). See [PLAN.md](PLAN.md) for the
design, phases and decisions, and [docs/phases/](docs/phases/README.md) for
the implementation phases.

## Performance

The XC7Z020's −1 speed grade is rated (DS187) for HDMI up to about
**1080p30**: OSERDES DDR 950 Mb/s per lane (1080p30 needs 742.5 Mb/s),
BUFIO 600 MHz, BUFG 464 MHz. This design runs **1080p60** through it (1,485 Mb/s
per lane, with a 742.5 MHz serial clock), bit-exact passthrough and H.264
capture at the same time, with a single encoder core on the same chip.
Every encoded frame decodes in ffmpeg to exactly the encoder's own
reconstruction.

**Encoder core, v0.1 vs v0.2** (cycle-accurate model of the RTL, 1080p, all
8 test sources; streams identical between the two). The needed clock is
cycles/MB × 489,600 MB/s for 1080p60, × 244,800 for 1080p30. The core runs at
**71.43 MHz**; v0.2 routes at 77.18 MHz.

| I frames (48: 8 sources × QP 0–20) | v0.1 | v0.2 |
|---|---|---|
| worst frame (noisy, QP 0), cycles/MB | 223.7 | **166.9** (−25 %) |
| clock it needs for 1080p60 / 1080p30 | 109.5 / 54.8 MHz | **81.7 / 40.9 MHz** |
| mean, cycles/MB | 154.3 | **139.0** (−10 %) |
| clock it needs for 1080p60 / 1080p30 | 75.6 / 37.8 MHz | **68.1 / 34.0 MHz** |

| 10-frame groups (IDR every 10, as on the board; 32: 8 sources × QP 0/8/16/24) | v0.1 | v0.2 |
|---|---|---|
| group average, cycles/MB | 147.0 | **135.1** (−8 %) |
| clock it needs for 1080p60 / 1080p30 | 72.0 / 36.0 MHz | **66.2 / 33.1 MHz** |
| worst group (noisy, QP 0), cycles/MB | 224.6 | **166.5** (−26 %) |
| clock it needs for 1080p60 / 1080p30 | 109.9 / 55.0 MHz | **81.5 / 40.8 MHz** |
| worst single frame, cycles/MB | 224.8 | **167.5** (−25 %) |
| clock it needs for 1080p60 / 1080p30 | 110.0 / 55.0 MHz | **82.0 / 41.0 MHz** |

The DDR input buffers absorb a frame that runs over its 1/60 s: the
average sets the sustained rate. At 71.43 MHz v0.2 sustains 1080p60 on 28 of
the 32 groups (v0.1: 23). The four it doesn't would need 809–1,562 Mb/s, far
above the 240 Mb/s cap. Within the cap (at most 490 bits/MB at 1080p60) both
cores average ~130 cycles/MB (64 MHz), and the worst group needs 67 MHz:
v0.2's gain is on dense frames, which means the large IDR frames and 1080p30
at high rates (up to ~980 bits/MB). For comparison, **the original hardh264
(2008) needed ~860–1,400 cycles/MB and could not reach 1080p30 with one
core.**

**A few of the tricks that got it there:**

- **HDMI out above the part's clock ratings.** The x5 serial clock (742.5 MHz)
  sat on a BUFG rated 464 MHz. It now comes from the I/O bank's own MMCM
  through a BUFIO, with the parallel clock from a BUFR ÷ 5. The open chipdb
  had no BUFR sites until we added them.
- **We measured the die.** Carry-chain time-to-digital converters on the board
  measured the clock-tree skew between clock regions (≈ 120 ps), and the
  measurement went into our nextpnr fork's timing model. The fork also learned
  DSP48E1, SERDES and PS7 timing from Project X-Ray's SDF data, which the open
  flow had not timed at all.
- **A placer that no longer gives up.** When a cell or a carry chain finds no
  legal site, our fork's legaliser moves cells aside instead of aborting a
  run that is an hour in. A placement that hung was rescued from the host's
  core dump with `-o place-from`.
- **Asking for more than we need.** The tools aim one PLL step faster than the
  chip runs (76.92 MHz instead of 71.43 MHz), and the router rips up nets by
  timing. On the same placement that alone was worth +4 MHz on the core
  clock and +15 MHz on the system clock.
- **CAVLC at four levels per clock**, with a 4-code run walker, and arithmetic
  done the cheap way: divide-by-3 as `v × 171 >> 9`, small LUT tables instead
  of dividers.
- **Pipelining for free.** A routed 13.7 ns ready loop between intra
  prediction and the transform became a register computed exactly one clock
  ahead: same output, same cycle count, the path gone.

## Repository layout (planned)

| Path | Contents |
|---|---|
| `PLAN.md` | Design, phased plan, decisions log |
| `docs/` | `phases/` (one file per phase, with checklist and results), `protocol.md` (control / mode B protocol) |
| `vendor/` | Third-party code with provenance notes: `vendor/ps7_init/` (unmodified), `vendor/hardh264/` (submodule: the project's fork, see `vendor/hardh264.md`) |
| `rtl/` | Verilog/SystemVerilog (Yosys-compatible) for the PL |
| `constraints/` | PYNQ-Z1 pin and timing constraints (XDC subset that nextpnr-xilinx understands) |
| `sim/` | cocotb testbenches, reference models (ffmpeg, CharLS, x264) |
| `formal/` | SymbiYosys proofs (`formal/run.sh`); see `formal/README.md` |
| `boot/` | U-Boot SPL configuration, device tree, SD-image assembly |
| `sw/pump/` | Bare-metal Cortex-A9 application (GEM, UDP, MPEG-TS mux, rate control, control port) |
| `sw/mirrorctl/` | PC tool (Rust) |
| `pynq/` | Pinned toolchain: Debian package versions, source submodules at fixed commits, `install.sh` / `env.sh` |

Directories are created as each phase starts.

## Mode A: bitstream, board package and recording by hand

**Bitstream from a routed `top.fasm`** (on the VM, repository root):

```bash
source pynq/env.sh
```
```bash
O=build/bit/my-image && mkdir -p $O
```
```bash
fasm2frames --part xc7z020clg400-1 --db-root "$PRJXRAY_DB_DIR/zynq7" /path/to/top.fasm $O/top.frames
```
```bash
xc7frames2bit --part_file "$PRJXRAY_DB_DIR/zynq7/xc7z020clg400-1/part.yaml" --part_name xc7z020clg400-1 --frm_file $O/top.frames --output_file $O/mode_a_top.bit
```

This path does no checks. In the route's `pnr.log`, the last `iter=` line must show `overused=0`, and the
"Max frequency" lines must show clk_core ≥ 71.43 MHz, clk_sys ≥ 125, clk_px, b.tx1 and tclk_buf ≥ 148.5, aclk ≥ 90.91.
With an unpacked host-package result (`build/results-<tag>/out/<job>/`), `rtl/top/bitstream.sh` does those checks
and writes `build/bit/results-<tag>-<job>/mode_a_top.bit`:

```bash
rtl/top/bitstream.sh build/results-cp41 EA
```

**Board package** (bitstream, pump, JTAG scripts, `mirrorctl`, checks) for the recording host, as
`build/handoff/<tag>.tgz`; take the next free `btNN` tag and a pump built from a clean tree (bt38's here):

```bash
tools/boardtest/make_bt.sh bt42 $O/mode_a_top.bit build/handoff/bt38/pump/pump.bin
```

**Recording** (on the recording host, in the unpacked package): `./run.sh` loads the board over JTAG and records.
To record from a board that is **already loaded** (no bitstream or pump reload):

```bash
./run.sh --no-load --seconds 60 --bitrate 100M
```

Other options (`--frames all|half`, `--qp-min N`, `--in-range auto|full|limited`, `--pattern`, `--sync`,
`--x265-crf N`, `--out DIR`, `--no-collect`): the header of `tools/boardtest/run.sh`. The drop-out counters while
mode A runs: `jtag_sw/hdmi_status.py --diag --watch 2 --json`.
