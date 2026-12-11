# Phase 0 results

Only the parts that Phases 1-3 depend on so far. Board items need the
hardware (see the procedures in `01-results.md`).

## Getting a bitstream onto the board without Linux (2026-12-10)

**JTAG, with openFPGALoader (pinned: Debian `openfpgaloader=0.13.1-1`).**
It has a `pynq_z1` board entry (FT2232 channel A, the on-board USB/JTAG on
the PROG/UART micro-USB port). With the boot-mode jumper **JP4 on JTAG**,
the BootROM waits for JTAG and the PL is configured directly:

```bash
openFPGALoader --detect                       # expect xc7z020 + the ARM DAP
openFPGALoader -b pynq_z1 build/hdmi/<top>/<top>.bit
```

This needs nothing from the rest of Phase 0: no U-Boot, no ps7_init, no
DDR, no PS7 instance. Phases 1-3 are PL-only designs clocked from the
125 MHz sysclk (H16) and the HDMI IN TMDS clock, so the JTAG path is
enough for all their hardware tests. Status and control of the RX designs
also go over the same cable: a BSCANE2 USER1 register read with OpenOCD
(`sw/jtag/hdmi_status.py`, `sw/jtag/pynq_z1.cfg`), no PS software.

The U-Boot SPL path (Phase 0 §4) is still needed later, to boot without a
PC attached and to load the PL from SD for Phases 5+ (PCAP). PL designs
for that path must instantiate `PS7` (PLAN.md §6); the Phase 1-3 test
bitstreams do not.

**What Phases 1-3 still need from Phase 0 (all on the board):**
- `openFPGALoader --detect` with the board attached (§1 sanity check).
- §3 blinky is covered by the Phase 1 bitstream: LED3 blinks from sysclk,
  which also answers the open question of whether the 125 MHz PL clock runs
  with the PS unconfigured (it comes from the Ethernet PHY on some Digilent
  boards).
- §3 primitive spike: the bitstream side is done (below); the 742.5 MHz
  OSERDES run is Phase 1's 1080p60 test, and the ISERDES/IDELAY run is
  Phase 2's.
- §2 HDMI pins: cross-checked against Xilinx/PYNQ
  `boards/Pynq-Z1/base/vivado/constraints/base.xdc` (branch image_v2.7):
  HDMI IN clock N18/P19 (N18 = IO_L13P_T2_MRCC_34, clock-capable), data
  V20/W20, T20/U20, N20/P20, HPD T19, DDC U14 (SCL) / U15 (SDA); HDMI OUT
  clock L16/L17, data K17/K18, K19/J19, J18/H18, HPD R19, DDC M17/M18. No
  CEC pin in that file. The HDMI OUT HPD pin's polarity (Digilent names it
  `hdmi_tx_hpdn`) is not assumed by the designs; LED2 (Phase 1) shows its
  level for a check.

Nothing blocks the hardware tests apart from physical access.

## Primitive spike, synthesis/P&R side (2026-12-10)

`rtl/hdmi/spike/spike_top.v`, built with `rtl/hdmi/build.sh spike_top`:
two cascaded MMCMs (125 -> 135 -> 742.5/148.5 MHz, all integer ratios),
OSERDESE2 10:1 master/slave pairs into TMDS_33 OBUFDS, IBUFDS -> MMCM on
the HDMI IN clock, IDELAYE2 (VAR_LOAD) -> ISERDESE2 1:10 master/slave,
IDELAYCTRL with a 200 MHz reference, BSCANE2, BUFGs. Every primitive
packs, places and routes with the pinned openXC7 nextpnr-xilinx, and
fasm2frames + xc7frames2bit produce a `.bit`.

| Primitive / attribute | Status in openXC7 (pinned) |
|---|---|
| MMCME2_ADV, integer and fractional CLKOUT0 | OK; output clocks get derived constraints |
| OSERDESE2 DDR, DATA_WIDTH 10, MASTER + SLAVE | OK |
| ISERDESE2 DDR, DATA_WIDTH 10, NETWORKING, MASTER + SLAVE | OK **with a workaround**: the slave must have D driven, so it is fed from the N leg of an `IBUFDS_DIFF_OUT` (ignored by a 1:10 slave); unused inputs (CLKDIVP, DDLY/D, OFB, DYNCLK*) must be left unconnected, not tied to 0 |
| IDELAYE2 VAR_LOAD, IDELAYCTRL | OK (IDELAYCTRL replicated per bank automatically) |
| TMDS_33 IBUFDS / IBUFDS_DIFF_OUT / OBUFDS | OK |
| BSCANE2 (JTAG_CHAIN 1) | OK |
| BUFG at 742.5 MHz | Routes; nextpnr does not check BUFG Fmax. 742.5 MHz exceeds the -1 data-sheet BUFG limit (as does 1.485 Gb/s on HR I/O), which is what the Phase 2 go/no-go tests |
| BUFIO / BUFR | Not used (BUFG clocking throughout) |

Timing is reported per clock domain by nextpnr; the 742.5 MHz domains
have no fabric paths (only OSERDES/ISERDES CLK pins). Per-design numbers
are in `01-results.md` - `03-results.md`.
