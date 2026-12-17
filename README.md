# fpga-video-mirror

HDMI video mirror on a **PYNQ-Z1** (Zynq XC7Z020):

- **1080p60 HDMI passthrough**, bit-exact, audio included.
- **Two capture modes**, streamed over Gigabit Ethernet:
  - **Mode A:** H.264 (hardh264) at 1080p30, CBR up to 240 Mb/s, sent as
    MPEG-TS over UDP.
  - **Mode B:** JPEG-LS, lossless or near-lossless (each sample within
    ±1–2).
- **`mirrorctl`** on the PC controls the board and records, either a
  bit-exact copy or an x265/FFV1 encode.
- Built with open-source tools only (openXC7). No Linux on the board.

**Status:** planning complete; implementation has not started. See
[PLAN.md](PLAN.md) for the design, phases and decisions, and
[docs/phases/](docs/phases/README.md) for the implementation phases
(currently Phase 0).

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
