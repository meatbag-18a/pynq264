# PYNQ-Z1: board facts and traps

Measured on this very board in the sibling project audio-mechanic
(`../audio-mechanic/pynq/`, BRINGUP.md / REPORT.md / CLAUDE.md, commit 90e130a,
2026-12-09/10), unless marked otherwise. That project runs Linux; only what applies
to this one (no Linux, bare metal) is kept here. The JTAG/boot files copied from it:
`jtag/` (`pynq-z1.cfg`, `bringup.sh`, `regs.tcl`, `ddr.tcl`, `spl.tcl`),
`tools/ps7_init_tcl.py`, `tools/build-uboot.sh`, `tools/serialsh.py`,
`boot/dts/zynq-pynq-z1.dts`, `boot/uboot.fragment`, `sw/memtest/`, and the PS7 / GP0
register logic in `rtl/ps7/`.

## Setup

- Jumpers: **JP4 boot mode → JTAG** (no SD card) or SD. **JP5 power → USB** works.
- Micro-USB into **PROG/UART (J14)**: FTDI FT2232H, USB ID `0403:6010`, "Digilent Adept
  USB Device". Channel A = JTAG, channel B = PS UART0 (`/dev/ttyUSB1`, 115200 8N1).
  OpenOCD/openFPGALoader detach `ftdi_sio` from channel A themselves.
- `BOOT_MODE` (`0xF800025C`) reads 0 when JP4 is on JTAG.

## JTAG

- **openFPGALoader needs `-c digilent`.** Its `-b pynq_z1` board entry, and OpenOCD's plain
  FT2232 layout, read an empty / all-ones chain: the Z1's FTDI needs the **Digilent HS1
  layout** (`ftdi layout_init 0x0088 0x008b`: ADBUS7 enables the JTAG buffer).
- Chain: PL TAP `0x23727093` (xc7z020, version 2), ARM DAP `0x4ba00477`. Silicon 3.1
  (PS_VERSION field 3).
- 10 MHz JTAG works (`zynq_7000.cfg` forces 1 MHz; `jtag/pynq-z1.cfg` sets 10 MHz after it).
- openFPGALoader prints NUL bytes: GNU `grep` then hides the rest of a pipeline as "binary".
  Use `grep -a`.
- OpenOCD's Tcl is Jim Tcl: no `min()`/`max()` in `expr`. OpenOCD logs to stderr.
- The DAP's **AHB-AP** (`target create ahb mem_ap -dap zynq.dap -ap-num 0`) reaches
  M_AXI_GP0 (0x40000000) directly, ~1.4 ms per read (17 ms through a halted CPU).

## PL without the PS

- A PL-only bitstream loaded over JTAG with JP4 = JTAG runs: the 125 MHz `sysclk` (H16)
  is alive with the PS unconfigured (blinky on LD0-LD3, DONE LED lit). This is what the
  HDMI Phase 1-3 bitstreams rely on.
- LEDs and RGB LEDs are active high; buttons active high with 10 kΩ pull-downs. The RGB
  LEDs are very bright at full drive (dim them with PWM).

## PS and PS/PL bus

- **ps7_init over JTAG** (`tools/ps7_init_tcl.py` turns the vendored tables into Tcl;
  `jtag/bringup.sh gate`): PLLs lock, `FPGA0_CLK_CTRL` = `0x00200500` (IO PLL ÷5 ÷2),
  **FCLK0 = 100.00 MHz** (5 s window over the AHB-AP).
- **M_AXI_GP0 works in the open flow** (Gate A: ID, scratch, FCLK counter over GP0).
- **Never touch the PL bus (0x40000000) while its side of GP0 isn't live** (after a power
  cycle, before ps7_init + post_config, PL unconfigured or held in reset, FCLK0 stopped):
  the interconnect *holds* the access, `CSW.TrInProg` stays set, and every later OpenOCD
  session fails to examine the AHB-AP ("JTAG-DP STICKY ERROR"). `ps7_post_config` with
  the PL loaded releases it (`jtag/bringup.sh gate` recovers). `pl_check` in
  `jtag/regs.tcl` refuses such accesses.
- **Never an SLCR soft reset** (`PSS_RST_CTRL`, `0xF8000200`), and never U-Boot `reset`
  on JTAG: it takes down CPU debug (DSCR timeouts) until power-off.
- `ps7_pre_config` (PL held in reset, PS→PL level shifters only) before ps7_init or a PL
  reload on a live board; `ps7_post_config` after.
  - Observed 2026-12-11 (this repo): after `jtag/bringup.sh hp0` (PS7 design, ps7_init with
    DDR, post_config, CPU0 halted), a plain `openFPGALoader` load of the PL-only
    passthrough bitstream, without pre_config, left both cores "halted" but unable to
    execute debug instructions (DSCR / InstrCompl timeouts on every later OpenOCD session,
    `jtag/bringup.sh pump` fails at ps7_init); the PL kept running (BSCAN status reads
    fine). Only a power cycle recovers. To leave a PS7 design for a PL-only one, power-cycle
    or pre_config first.

## DDR

- ISSI IS43TR16256A-125KBL, 4 Gbit ×16 DDR3 (512 MB, 16-bit bus). The vendored ps7_init
  geometry matches; timings at DDR3-1050 are within the part's limits.
- **Memtest (sw/memtest, all 512 MB from address 0, MMU/caches off): 1 pass, 361 s,
  0 errors.** U-Boot `mtest` agrees. The vendored trace-delay ratios work on this board.
- DDR starts at address 0: bare-metal C needs `-fno-delete-null-pointer-checks`.
- To see DDR at 0 from the CPU: OCM all high (`OCM_CFG` = 0x1F) and SCU filter start 0,
  as U-Boot's `arch_cpu_init` does (memtest does it).

## U-Boot SPL / proper (JTAG, no SD card)

- SPL from OCM at 0x0 runs the vendored ps7_init (MIO, PLLs, DDR), "boots from RAM":
  jumps to 0x4000000 (CONFIG_TEXT_BASE). Observed there (U-Boot 2026.01): `Model: Digilent
  PYNQ-Z1`, `DRAM: 512 MiB`, `Zynq>` prompt in ~20 s. Here U-Boot is the pinned v2026.10
  (`make uboot`); it builds (SPL 126 KB) but hasn't run on the board yet.
- AHB-AP loads bypass CPU0's caches: `cpu_clean` (`jtag/spl.tcl`) before jumping into
  freshly loaded code, or U-Boot proper traps (Undefined at 0x40).
- DDR keeps its contents through the SPL's DDR re-init: `spl_run` parks a `b .` at
  0x4000000 so the SPL doesn't start a stale image.
- After any earlier OS boot CPU1 keeps running stale code: `cpu1_park` before a chain.
- USB PHY (TI TUSB1210, MIO 28-39) needs a reset pulse on **MIO 46** (active low) after
  power-up: `gpio clear 46; gpio input 46` in PREBOOT (`boot/uboot.fragment`).
- U-Boot can load the PL from SD in PREBOOT (`fpga loadb`); its zynqpl driver enables the
  level shifters afterwards.

## Schematic checks (Digilent rev C.0)

- MIO in the vendored ps7_init: QSPI 1-6, UART0 14/15, GEM0 16-27, USB ULPI 28-39, SD0
  40-45, MDIO 52/53, ETH reset/int GPIO 9/10, USB over-current 11, USB PHY reset 46: all
  match.
- **SD card detect is wrong in the vendored ps7_init** (`CD_SEL = 56`, EMIO): the board has
  it on **MIO 47**, active low. The DT uses `cd-gpios = <&gpio0 47 1>`; the vendored file
  stays unchanged.
- USB VBUS is switched by the PHY's CPEN (ULPI DrvVbus) through a TPS2051; ID tied to GND.
- PS_CLK 50 MHz.
- **Ethernet:** RTL8211E on MIO 16-27 (RGMII), MDIO 52/53, PHY reset MIO 9 (active low: the
  pin ps7_init's "ENET0 RESET" block pulses), PHY interrupt MIO 10. PHY address and RGMII
  delays not yet checked on hardware (Phase 0 §5: `sw/pump` scans MDIO and can switch the
  delays at run time). GEM0 is enabled in the DT as `rgmii-id` without a phy-handle (to be
  confirmed). The Zynq-7000 GEM has no jumbo-frame support.
- Ethernet, measured 2026-12-11 (bare-metal pump): RTL8211E at MDIO address **1**; RGMII
  needs **both** PHY-internal delays (TX and RX), which the board's straps already select;
  `rx`/`tx`/`none` alone fail. Factory MAC 00:18:3e:02:3c:5b in the QSPI (S25FL-S) OTP.
- HDMI pins: cross-checked against Xilinx/PYNQ `base.xdc` (this project,
  `docs/phases/00-results.md`).
