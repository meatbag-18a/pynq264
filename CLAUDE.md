# Project conventions

Read `PLAN.md` first. Its decisions log (§13) is authoritative; don't
re-open a decision there without the user asking.

## Hard constraints
- **Board: PYNQ-Z1** (XC7Z020-1CLG400C). **No additional hardware
  purchases** or adapter boards.
- **Open-source toolchain only:**
  - FPGA flow: Yosys → nextpnr-xilinx (openXC7) → Project X-Ray.
  - No Vivado and no Xilinx IP in the build.
  - The only Vivado-derived artifact is the vendored
    `vendor/ps7_init/pynq-z1/ps7_init_gpl.c`.
- **No Linux on the board.** U-Boot SPL boots, then a bare-metal
  application runs (`sw/pump/`). The ARM never touches pixel data.
- **Passthrough must never depend on the capture path.** It is a
  symbol-level repeater, and capture taps it.
- **No HDCP** implementation or circumvention.

## Code conventions
- **RTL:**
  - Verilog-2005 / the SystemVerilog subset Yosys accepts.
  - VHDL is allowed only for vendored hardh264 (via ghdl-yosys-plugin).
  - Instantiate Xilinx primitives (`ISERDESE2`, `MMCME2_ADV`, `PS7`, …)
    directly, only where needed, and keep them in thin wrapper modules.
- Every RTL block gets a cocotb testbench before going on hardware. Use
  bit-exact reference models where they exist: CharLS for JPEG-LS, ffmpeg
  decode for H.264, a known PCM signal for audio.
- **Vendored code** goes under `vendor/<name>/`, unmodified, with a README
  giving source URL, commit, checksum and licence. Local changes go in
  separate files or as patches.
- Builds are reproducible from a pinned toolchain container (`tools/`).

## Fixed parameters (from PLAN.md)
- Board IP `192.168.1.254/24`. Control UDP port 5000. Stream port 5004
  (default), sent only to the PC that sends `start`.
- Mode A:
  - H.264 Baseline, 1080p30 (1080p60 later);
  - CBR default, 1–240 Mb/s, default 240;
  - IDR every 10 frames, full range, Level 5.1;
  - MPEG-TS, with audio as SMPTE 302M LPCM.
- Mode B: JPEG-LS RGB 4:4:4, K = 4 column tiles, NEAR ≤ 2 fallback,
  flagged per frame.

## Environment notes
- Dev host is a Qubes OS VM. The PYNQ-Z1's USB (JTAG/UART) has to be
  attached to this qube (`qvm-usb attach`).
- Receiving the board's UDP stream in a qube needs inbound forwarding
  through sys-net/sys-firewall, or a NIC assigned to a dedicated qube. See
  `docs/phase0.md`.
