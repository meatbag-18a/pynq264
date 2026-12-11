# Phase 0: Platform and boot chain

**Goal:** get the PYNQ-Z1 booting our own code with no Vivado and no
Linux:
- an open-source FPGA build flow that produces working bitstreams;
- a boot chain (U-Boot SPL + vendored ps7_init) that brings up DDR and
  loads the PL;
- a bare-metal ARM program that talks over UART and Gigabit Ethernet.

It also proves that the open toolchain handles the fast I/O primitives that
HDMI needs, before any real RTL is written.

**Depends on:** nothing. This is the first phase.
**Status:** in progress. The toolchain (§1) is built; the primitive
spike's bitstream side is done; everything else is open. Phases 1-3 load
bitstreams over JTAG and need no boot chain
([00-results.md](00-results.md)).

**Exit criteria:**
- reproducible build from source to SD image, with no Vivado;
- the board boots, passes a DDR test, and answers ping at 192.168.1.254;
- ≥ 900 Mb/s UDP from the board;
- the SERDES/MMCM spike runs at 742.5 MHz.

## 1. Toolchain (this machine)
Versions are pinned in `pynq/` (see `pynq/README.md`): Debian packages in
`debs.txt`, sources as submodules, built into `pynq/opt` by
`pynq/install.sh`.

- [ ] Make room on `/home`: about 6 GB needed, 4.6 GB free as of
  2026-12-09.
- [x] First `pynq/install.sh` run. The GHDL plugin needed GHDL built from
  source; the pip lock file is committed.
- [ ] Sanity checks:
  - `yosys -V` (0.71);
  - `yosys -m ghdl -p 'help ghdl'`;
  - `nextpnr-xilinx --help`;
  - `fasm2frames --help`;
  - `openFPGALoader --detect` with the board attached (should show the ARM
    DAP + xc7z020).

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
  - 2026-12-10: the synthesis/P&R/bitstream side is done for every
    primitive above ([00-results.md](00-results.md), including an
    ISERDESE2 slave workaround). The hardware runs are the Phase 1 (OSERDES
    at 742.5 MHz) and Phase 2 (ISERDES/IDELAY) tests.
- [ ] GHDL + Yosys smoke test: synthesise vendored hardh264 (unmodified)
  for xc7z020 and note resources and Fmax. (This is a read-only probe ahead
  of Phase 6.)

## 4. Boot chain
- [ ] U-Boot (pinned `pynq/src/u-boot`, v2026.10) `xilinx_zynq_virt_defconfig`, PYNQ device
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
- [ ] `make sdimage` (with `pynq/env.sh` sourced) builds everything from a
  clean checkout.
- [ ] Results recorded in `docs/phases/00-results.md`: primitive support,
  timing, UDP throughput, memtest.
