# Phase 0 checklist: platform and boot chain

This expands PLAN.md §11 Phase 0 into concrete steps. Nothing here has been
done yet.

**Exit criteria:**
- reproducible build from source to SD image, with no Vivado;
- the board boots, passes a DDR test, and answers ping at 192.168.1.254;
- ≥ 900 Mb/s UDP from the board;
- the SERDES/MMCM spike runs at 742.5 MHz.

## 0. Decisions needed before writing code
- [ ] **Project licence.**
  - Vendored ps7_init is MIT-style and hardh264 is BSD-style. Both are
    compatible with anything.
  - Reusing WangXuan95's GPL-3.0 JPEG-LS code would force GPL-3.0 on the
    whole project. Otherwise MIT, BSD-2 or Apache-2.0 are all open.
- [ ] Branch naming: the repo is on `master`, and tooling expects `main` for
  PRs. Rename it if a remote will be added.

## 1. Host environment (this machine)
State found on 2026-12-09:

| Tool | Status |
|---|---|
| python3, docker, ffmpeg, vlc | present |
| ffmpeg: libx265, ffv1, flac encoders; jpegls, s302m decoders | present |
| yosys, nextpnr-xilinx, prjxray tools, ghdl + ghdl-yosys-plugin | **missing** |
| openFPGALoader, openocd, arm-none-eabi-gcc, dtc, mkimage | **missing** |
| verilator, iverilog, cocotb | **missing** |
| cargo/rustc (for mirrorctl) | **missing** |

- [ ] **Toolchain container** `tools/Dockerfile`, pinned by digest or
  commit. It contains:
  - FPGA flow: yosys, nextpnr-xilinx, prjxray + prjxray-db (xc7z020),
    ghdl + ghdl-yosys-plugin;
  - simulation: verilator, iverilog, cocotb;
  - ARM side: `arm-none-eabi-gcc`, `arm-linux-gnueabihf-gcc` for U-Boot,
    dtc, mkimage (u-boot-tools);
  - board access: openFPGALoader, openocd.
  - Candidate base: the openXC7 container (`regymm/openxc7`, as used in the
    Mender write-up). Extend it rather than build everything from source.
- [ ] Rust toolchain (rustup) on the host for `mirrorctl`. ffmpeg is already
  present.
- [ ] **Qubes USB:** attach the PYNQ-Z1's FTDI (JTAG + UART) to this qube
  with `qvm-usb attach`. Confirm openFPGALoader sees the chain (ARM DAP +
  xc7z020 TAP) and the UART enumerates as `/dev/ttyUSB1`.
- [ ] **Qubes networking for 240–900 Mb/s UDP:** decide how the board's
  stream reaches the recording qube:
  - (a) Assign a physical NIC (or a USB-Ethernet adapter you already own)
    directly to a dedicated qube via PCI/USB passthrough, and connect the
    board point-to-point on 192.168.1.0/24. **Recommended:** no NAT and full
    throughput.
  - (b) Forward UDP 5004 (and the replies on 5000) through sys-net →
    sys-firewall → AppVM. Measure the throughput: Qubes' inter-VM
    networking may struggle near 900 Mb/s (mode B).
  - Whichever is chosen, the PC side needs an address on 192.168.1.0/24,
    e.g. 192.168.1.10.

## 2. Board facts to verify (PYNQ-Z1 schematic, UG585)
- [ ] HDMI IN and OUT TMDS pins, banks, and the HPD/DDC/CEC pins. The
  source to cross-check is PYNQ's `boards/Pynq-Z1` constraints; Digilent's
  site blocked automated access, and its xdc repo has no PYNQ-Z1 file.
  - HDMI IN must land on clock-capable pins for the TMDS clock (MRCC/SRCC).
- [ ] Ethernet: RTL8211E-VL on MIO 16–27 (RGMII), MDIO on MIO 52/53, PHY
  address, and PHY reset GPIO.
- [ ] Whether a factory MAC address is stored in the QSPI flash's OTP area.
  Otherwise derive a locally administered MAC from the device DNA.
- [ ] UART0 on MIO 14/15 (matches the vendored ps7_init, which enables
  UART0).
- [ ] SD0 card-detect/write-protect: the vendored ps7_init sets
  `SDIO0_CD_SEL = 56` and `SDIO0_WP_SEL = 55`. Check these are right for the Z1 (possibly inherited from
  another board, per the upstream warning).
- [ ] DDR3 part and timing parameters vs the `ps7_ddr_init_data_3_0` table.

## 3. FPGA flow bring-up
- [ ] Blinky (LEDs, 125 MHz PL clock from the Ethernet PHY's CLK125 or the
  board oscillator; check which feeds the PL) via openXC7 → loaded over
  JTAG with openFPGALoader.
- [ ] Blinky with `PS7` instantiated and `FCLKCLK[0]` used as the clock
  (needed for safe PCAP loading later).
- [ ] **Primitive spike:**
  - `MMCME2_ADV` generating 148.5 / 742.5 MHz;
  - `OSERDESE2` 10:1 (master/slave) driving a `TMDS_33` output;
  - `ISERDESE2` + `IDELAYE2` + `IDELAYCTRL` loopback (HDMI OUT → IN cable)
    with a PRBS check;
  - `BUFIO`/`BUFR` clocking.
  - Record which primitives and attributes openXC7 handles, and the timing
    it reports.
- [ ] GHDL + Yosys smoke test: synthesise vendored hardh264 (unmodified)
  for xc7z020 and note resources and Fmax. (This is a read-only probe ahead
  of Phase 6.)

## 4. Boot chain
- [ ] U-Boot (current mainline) `xilinx_zynq_virt_defconfig`, PYNQ device
  tree (from the flokli/pynq patch set, rebased), and SPL with the vendored
  `ps7_init_gpl.c`.
- [ ] SD card layout: FAT partition with `boot.bin` (SPL) + `u-boot.img`
  or a FIT image holding the bitstream and the bare-metal ELF.
- [ ] SPL/U-Boot loads the bitstream (PCAP), then `go`/jumps to the
  bare-metal app. The goal is an SPL-only path if practical.
- [ ] DDR memtest from U-Boot (`mtest`) across all 512 MB, plus a long soak
  run.

## 5. Bare-metal networking
- [ ] UART "hello" from `sw/pump/` (startup code, MMU/caches, GIC; no
  vendor BSP).
- [ ] GEM0 + RTL8211E bring-up over MDIO: link at 1000 Mb/s, RGMII clock
  delays correct.
- [ ] ARP + ICMP echo at 192.168.1.254 → `ping` from the PC.
- [ ] UDP TX from DDR with zero-copy scatter-gather descriptors and checksum
  offload. Measure with a simple receiver: target ≥ 900 Mb/s at 1472-byte
  payloads, and jumbo frames if the PC NIC allows.
- [ ] UDP control port 5000 skeleton (`status`, `start`, `stop`,
  keepalive).

## 6. Done = Phase 0 exit
- [ ] `make sdimage` (inside the container) builds everything from a clean
  checkout.
- [ ] Results recorded in `docs/phase0-results.md`: primitive support,
  timing, UDP throughput, memtest.
