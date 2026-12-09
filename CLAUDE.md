# Project conventions

Read `PLAN.md` first. Its decisions log (§13) is authoritative; don't
re-open a decision there without the user asking. Implementation phases
are in `docs/phases/` (index: `docs/phases/README.md`). Tick checklist
items and update a phase's status as work lands.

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
  - VHDL is allowed only in hardh264 (`vendor/hardh264`, the project's
    fork), via ghdl-yosys-plugin and GHDL v6.1.0, both from `pynq/`.
  - Instantiate Xilinx primitives (`ISERDESE2`, `MMCME2_ADV`, `PS7`, …)
    directly, only where needed, and keep them in thin wrapper modules.
- Every RTL block gets a cocotb testbench before going on hardware. Use
  bit-exact reference models where they exist: CharLS for JPEG-LS, ffmpeg
  decode for H.264, a known PCM signal for audio.
- **Third-party code** goes under `vendor/<name>/`:
  - **Used as is:** copied in unmodified, with a README giving source URL,
    commit, checksum and licence (e.g. `vendor/ps7_init/`).
  - **Modified:** fork it on GitHub (meatbag-18a) and add the fork as a git
    submodule with its full upstream history. Changes are commits on the
    fork; this repository pins the fork commit. Provenance goes in
    `vendor/<name>.md`. Example: `vendor/hardh264`.
  - In a fork, commit as meatbag-18a
    (`145869052+meatbag-18a@users.noreply.github.com`), set in the
    submodule's local git config (the global config differs). Never
    rewrite upstream commits or their authorship.
- **No Docker or other containers.** Tool versions are pinned in `pynq/`
  (`debs.txt`, submodules at fixed commits, `install.sh`).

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
- Dev machine: a Debian 13 AppVM. Its root filesystem resets on reboot, so
  rerun `pynq/install.sh`, then `source pynq/env.sh`.
- `mirrorctl` runs on a different PC, the recording machine.
- Private project: there's no licensing work to do.
- **Never rename, delete or force-push git branches** unless the user asks.
