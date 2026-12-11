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
spike's bitstream side is done; board facts, PS7/GP0, DDR and U-Boot over
JTAG were proven on this board by the sibling project audio-mechanic and
their files copied here (2026-12-10, [board notes](../board/pynq-z1.md));
this repo's JTAG flow passed on the board on 2026-12-10 (scan, Gate A,
DDR test, U-Boot v2026.10 to `Zynq>`); the SD boot image (SPL-only: SPL → PL → `sw/pump`) builds (`make sdimage`)
but has not booted on the board yet; the `sw/pump` skeleton ran on the board
over JTAG (2026-12-10); its Gigabit Ethernet code (GEM0/RTL8211E, ARP/ping,
UDP control port, zero-copy UDP stream) is written and host-tested but **not
yet run on the board** (2026-12-11). Phases 1-3 load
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
    DAP + xc7z020). **Use `-c digilent`**: `-b pynq_z1` reads an empty chain
    (measured on this board in audio-mechanic, [board notes](../board/pynq-z1.md)).

## 2. Board facts to verify (PYNQ-Z1 schematic, UG585)
- [ ] HDMI IN and OUT TMDS pins, banks, and the HPD/DDC/CEC pins. The
  source to cross-check is PYNQ's `boards/Pynq-Z1` constraints; Digilent's
  site blocked automated access, and its xdc repo has no PYNQ-Z1 file.
  - HDMI IN must land on clock-capable pins for the TMDS clock (MRCC/SRCC).
- [ ] Ethernet: RTL8211E-VL on MIO 16–27 (RGMII), MDIO on MIO 52/53, PHY
  address, and PHY reset GPIO.
  - PHY reset is MIO 9, active low: the vendored ps7_init's "ENET0 RESET"
    block drives exactly that pin (GPIO bank 0 bit 9, low 1 ms). MIO 10 is the
    PHY interrupt (both GPIO in ps7_init). The PHY address and the RGMII delays
    are found by pump's MDIO scan / `delay` command: **hardware pending**.
- [ ] Whether a factory MAC address is stored in the QSPI flash's OTP area.
  Otherwise derive a locally administered MAC from the device DNA.
  - pump reads the flash's JEDEC ID and, on a Spansion S25FL-S, OTP
    0x00-0x27 (read-only commands) and uses OTP 0x20 if it holds a MAC
    (Digilent's location on its S25FL-S boards). **Hardware pending.**
  - The device DNA can't be read from the PS without a PL design (DNA_PORT is
    in the PL). Fallback instead: a locally administered MAC hashed from the
    S25FL-S's factory 128-bit random number (OTP 0x00-0x0F), else a fixed
    build-time one ([sw/pump/README.md](../../sw/pump/README.md)).
- [x] UART0 on MIO 14/15 (matches the vendored ps7_init, which enables
  UART0). Schematic-checked, and U-Boot's console ran there (audio-mechanic,
  2026-12-09; [board notes](../board/pynq-z1.md)).
- [x] SD0 card-detect/write-protect: the vendored ps7_init sets
  `SDIO0_CD_SEL = 56` and `SDIO0_WP_SEL = 55`. Check these are right for the Z1 (possibly inherited from
  another board, per the upstream warning).
  - **Wrong:** card detect is MIO 47, active low. The device tree
    (`boot/dts/zynq-pynq-z1.dts`) uses `cd-gpios` on MIO 47; ps7_init stays
    unchanged (audio-mechanic schematic check, booted from SD there).
- [x] DDR3 part and timing parameters vs the `ps7_ddr_init_data_3_0` table.
  IS43TR16256A-125KBL; geometry matches, timings within limits at DDR3-1050
  (audio-mechanic; see the memtest below).

## 3. FPGA flow bring-up
- [x] Blinky (LEDs, 125 MHz PL clock from the Ethernet PHY's CLK125 or the
  board oscillator; check which feeds the PL) via openXC7 → loaded over
  JTAG with openFPGALoader.
  - audio-mechanic, same board and flow, 2026-12-09: the 125 MHz clock on
    H16 runs with the PS unconfigured (JTAG boot), LEDs count.
- [x] Blinky with `PS7` instantiated and `FCLKCLK[0]` used as the clock
  (needed for safe PCAP loading later).
  - audio-mechanic's Gate A on this board: ps7_init over JTAG, FCLK0 =
    100.00 MHz, register access over M_AXI_GP0. Copied here as
    `rtl/ps7/` + `ps7_gate_top` (builds, cocotb bench passes) and
    `jtag/bringup.sh gate`; not yet re-run from this repo.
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
- [x] U-Boot (pinned `pynq/src/u-boot`, v2026.10) `xilinx_zynq_virt_defconfig`, PYNQ device
  tree (from the flokli/pynq patch set, rebased), and SPL with the vendored
  `ps7_init_gpl.c`.
  - Done with audio-mechanic's device tree (written from the schematic) and
    config fragment instead of the flokli patch set: `make uboot` builds SPL
    (126 KB) + proper from the pinned v2026.10. The same files booted to a
    `Zynq>` prompt over JTAG with U-Boot 2026.01 there. v2026.10 from this
    repo reached `Zynq>` over JTAG on 2026-12-10 (`jtag/bringup.sh spl`;
    stop autoboot with a key, [00-results.md](00-results.md)).
- [x] SD card layout: FAT partition with `boot.bin` (SPL) + `u-boot.img`
  or a FIT image holding the bitstream and the bare-metal ELF.
  - 2026-12-10: `make sdimage` → `build/sdimage/sd.img` (MBR, 64 MiB FAT32)
    and loose `build/sdimage/boot/{boot.bin,u-boot.img}`; `u-boot.img` is a
    FIT of `pump.bin` (raw binary, not the ELF) + the bitstream
    (`boot/pump-fpga.its`, [boot/README.md](../../boot/README.md),
    [00-results.md](00-results.md)). Checked offline only.
- [ ] SPL/U-Boot loads the bitstream (PCAP), then `go`/jumps to the
  bare-metal app. The goal is an SPL-only path if practical.
  - [x] SPL-only path chosen and built: the SPL loads the FIT's `fpga`
    loadable through zynqpl (PCAP) and jumps to pump at 0x04000000; code
    paths read in v2026.10 (boot/README.md).
  - [ ] **Hardware pending:** write the card, JP4 → SD, see `FPGA image
    loaded from FIT` and the pump banner on UART0, LD2/LD3 blinking.
- [ ] DDR memtest from U-Boot (`mtest`) across all 512 MB, plus a long soak
  run.
  - [x] All 512 MB, bare metal (`sw/memtest`, `jtag/bringup.sh ddr`): one
    pass, 0 errors in audio-mechanic on this board (2026-12-09), and
    `MEMTEST PASS` from this repo (`ddr 1`, 2026-12-10).
  - [ ] Long soak run (`jtag/bringup.sh ddr 20`).

## 5. Bare-metal networking
- [x] UART "hello" from `sw/pump/` (startup code, MMU/caches, GIC; no
  vendor BSP). Ran on the board over JTAG on 2026-12-10 (`jtag/bringup.sh
  pump` and `pump spl`): banner, all self-tests PASS, echo and heartbeat
  ([00-results.md](00-results.md)).
  - [x] Skeleton written and building (2026-12-10): `make pump` (warning-free,
    9.8 KB `pump.bin`, linked for DDR at 0x04000000), `make pump-test` (host
    test of the printf core and the clock/baud arithmetic against the
    ps7_init values) passes; `jtag/bringup.sh pump` / `pump spl` loaders
    ([sw/pump/README.md](../../sw/pump/README.md), [00-results.md](00-results.md)).
  - [x] On the board (2026-12-10): banner and self-test PASS lines on UART0
    via both loaders; typed characters echo (`rx` count matches).
- [x] GEM0 + RTL8211E bring-up over MDIO: link at 1000 Mb/s, RGMII clock
  delays correct.
  - [x] Code (2026-12-11, `sw/pump/gem.c`, `phy.c`): GEM0 reset, TX clock
    per link speed (125/25/2.5 MHz from the IO PLL), MAC, descriptor rings
    (uncached section), polled; MDIO scan 0-31, PHY reset on MIO 9,
    autonegotiation, link polling; RGMII delays selectable at run time
    (`delay strap|none|tx|rx|both`, default both). `make pump` warning-free,
    host tests pass ([00-results.md](00-results.md)).
  - [x] On the board (2026-12-11): PHY at MDIO address 1, link 1000 Mb/s
    full duplex; RGMII delays **both** (= the board's straps) work, `rx`,
    `tx` and `none` do not ([00-results.md](00-results.md)). Default stays
    `both`, matching the DT's `rgmii-id`.
  - [x] GEM0 enabled in `boot/dts/zynq-pynq-z1.dts` (`rgmii-id`, no
    phy-handle: U-Boot scans for the PHY), marked to be confirmed; `make
    uboot` builds.
- [x] ARP + ICMP echo at 192.168.1.254 → `ping` from the PC.
  - [x] Code + host tests against reference packets built in Python (ARP
    reply/request, echo reply, padding, drops of bad checksums, fragments,
    other IPs, broadcast pings, other protocols); counters in `net`.
  - [x] On the board (2026-12-11): 500/500 pings at 1400 B, 2 ms interval.
- [x] UDP TX from DDR with zero-copy scatter-gather descriptors and checksum
  offload. Measure with a simple receiver: target ≥ 900 Mb/s at 1472-byte
  payloads, and jumbo frames if the PC NIC allows.
  - [x] Code: per datagram a CPU-built header buffer (Eth/IP/UDP + 16-byte
    test header) + a descriptor pointing straight at a DDR pattern area; GEM
    IP/UDP checksum offload; UART `tput <ip> [port] [s] [mbps] [len]`;
    `tools/udprecv.py` (throughput, loss, payload check).
  - Jumbo frames: **not possible** on the Zynq-7000 GEM (no jumbo support;
    max frame 1536 B), so 1472-byte payloads are the maximum
    ([docs/protocol.md](../protocol.md)).
  - [x] On the board (2026-12-11): **957.0 Mb/s** UDP payload over 10 s at
    1472 B (line rate), 0 bad payloads; 80 of 812,989 datagrams (0.01 %)
    lost, all in the first ~2.5 s, on the PC side ([00-results.md](00-results.md)).
- [x] UDP control port 5000 skeleton (`status`, `start`, `stop`,
  keepalive).
  - [x] Code + host tests (`sw/pump/ctrl.c`): `start [port]` streams the
    test datagrams to the requester, keepalive timeout 5 s (clients send one
    per second); `tools/pumpctl.py`; protocol draft in
    [docs/protocol.md](../protocol.md).
  - [x] On the board (2026-12-11): `pumpctl.py` works (user-reported).

## 6. Done = Phase 0 exit
- [ ] `make sdimage` (with `pynq/env.sh` sourced) builds everything from a
  clean checkout.
- [ ] Results recorded in `docs/phases/00-results.md`: primitive support,
  timing, UDP throughput, memtest.
