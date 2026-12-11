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
