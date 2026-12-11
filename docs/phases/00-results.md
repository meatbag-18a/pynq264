# Phase 0 results

Only the parts that Phases 1-3 depend on so far. Board items need the
hardware (see the procedures in `01-results.md`).

## Getting a bitstream onto the board without Linux (2026-12-10)

**JTAG, with openFPGALoader (pinned: Debian `openfpgaloader=0.13.1-1`)**, on
the PROG/UART micro-USB port (FT2232H "Digilent Adept USB Device",
`0403:6010`, JTAG on channel A). With the boot-mode jumper **JP4 on JTAG**
the BootROM waits for JTAG and the PL is configured directly. Measured on
this board in the sibling project audio-mechanic (2026-12-09,
`docs/board/pynq-z1.md`): the cable needs **`-c digilent`** (Digilent HS1
layout, ADBUS7 enables the JTAG buffer); openFPGALoader's own
`-b pynq_z1` entry sees an empty chain.

```bash
openFPGALoader -c digilent --detect           # xc7z020 (idcode 0x3727093) + the ARM DAP
openFPGALoader -c digilent build/hdmi/<top>/<top>.bit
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

## Boot chain and PS/PL files from audio-mechanic (2026-12-10)

The sibling project audio-mechanic brought this board up over JTAG on
2026-12-09: ps7_init over JTAG, Gate A (PS7 + M_AXI_GP0 registers, FCLK0 =
100.00 MHz), a full 512 MB DDR test with 0 errors, and U-Boot SPL + proper to a
`Zynq>` prompt. Its files are copied here, adapted (sources named in each
file; facts and traps in [docs/board/pynq-z1.md](../board/pynq-z1.md)):

| Here | What | Checked in this repo |
|---|---|---|
| `jtag/pynq-z1.cfg`, `jtag/bringup.sh`, `jtag/regs.tcl`, `jtag/ddr.tcl`, `jtag/spl.tcl` | OpenOCD/openFPGALoader flow: scan, load, gate, ddr, spl | scripts only |
| `tools/ps7_init_tcl.py` | vendored ps7_init tables -> OpenOCD Tcl | generates `build/jtag/ps7_init.tcl` |
| `rtl/ps7/ps7_gp0.v`, `rtl/ps7/ps7_regs.v`, `rtl/ps7/top/ps7_gate_top.v` | PS7 + GP0 register block, Gate A design | cocotb bench passes; builds (FCLK0 domain 348 MHz at 100) |
| `sw/memtest/` | bare-metal DDR test (OCM) | `make memtest` builds (1.9 KB) |
| `boot/dts/zynq-pynq-z1.dts`, `boot/uboot.fragment`, `tools/build-uboot.sh` | U-Boot SPL + proper; PREBOOT loads `mirror.bit` from SD | `make uboot` builds from the pinned v2026.10 (SPL 126 KB, proper 1.06 MB) |
| `tools/serialsh.py` | UART0 console tool (`watch`) | - |

Board steps (JP4 = JTAG, USB on PROG/UART; not yet run from this repo):

```bash
jtag/bringup.sh scan          # xc7z020 + ARM DAP
make ps7_gate_top && jtag/bringup.sh gate     # GATE PASS, FCLK0 ~100.00 MHz; LD2/LD3 blink
make memtest && jtag/bringup.sh ddr 1         # MEMTEST PASS (~6 min per pass)
python3 tools/serialsh.py watch 40 &          # console on /dev/ttyUSB1
make uboot && jtag/bringup.sh spl             # SPL banner, then U-Boot v2026.10, Zynq> prompt
```

## sw/pump bare-metal skeleton (2026-12-10, builds; not yet run on the board)

`sw/pump/` ([README](../../sw/pump/README.md)): startup (`start.S`: vectors, CPU1 parked,
per-mode stacks, VFP/NEON, BSS), flat MMU table with DDR write-back cached, PL/peripherals
strongly ordered/device, L1 + PL310 L2 and range maintenance for DMA, GIC + IRQ dispatch, global
timer (clock/delays) + private timer (1 kHz tick), UART0 at 115200 with a tiny printf. No vendor
BSP; `arm-none-eabi-gcc` 14.2 with `-Wall -Wextra`, warning-free.

- **Load/entry address 0x04000000** (U-Boot's `CONFIG_TEXT_BASE` / `CONFIG_SYS_UBOOT_START`):
  the SPL jumps there in JTAG "boot from RAM" mode and places a "U-Boot" payload there from SD,
  so pump.bin can replace U-Boot proper on both paths; over JTAG it is a plain DDR address above
  the OCM/SCU-filter hole. pump remaps OCM high and sets the SCU filter to 0 itself.
- **Clocks** are computed at run time from the SLCR (ps7_init values: CPU 650 MHz, CPU_3x2x
  325 MHz, UART ref 100 MHz); the UART divisor search gives CD 124 / BDIV 6 = 115207 baud, the
  same as ps7_init (`make pump-test`, 37 checks, also printf vs libc).
- Size: 9.8 KB `pump.bin`; image incl. BSS, MMU table and stacks 0x04000000-0x04019800.
- Board commands: `jtag/bringup.sh pump` (OpenOCD ps7_init + DDR, load, `cpu_clean`, jump) or
  `jtag/bringup.sh pump spl` (through U-Boot SPL), with `tools/serialsh.py watch` on
  /dev/ttyUSB1. Expected output and pass criteria: the README. **Not run yet.**

## SD boot image, SPL-only (2026-12-10, built and checked offline; not yet booted)

`make sdimage [BIT=file.bit]` ([boot/README.md](../../boot/README.md)) builds U-Boot and pump,
then `tools/build-sdimage.sh` (no root, no mounts: sfdisk, mkfs.fat, mtools, all pinned in
`pynq/debs.txt`):

- `build/sdimage/boot/boot.bin`: U-Boot's `spl/boot.bin` (Zynq boot header + SPL, 128304 B).
- `build/sdimage/boot/u-boot.img`: FIT (`mkimage -E`) from `boot/pump-fpga.its`: `pump`
  (firmware, os u-boot, load = entry = 0x04000000, 9848 B) + `fpga` (load 0x10000000,
  4045564 B: `tools/bit2bin.py` output, headerless and byte-swapped). `BIT=` uses
  `boot/pump.its` (pump only). Default BIT is the stand-in
  `build/hdmi/ps7_gate_top/ps7_gate_top.bit` (PS7 + GP0; LD3/LD2 blink) until `mirror.bit`
  exists.
- `build/sdimage/sd.img`: 65 MiB, MBR (id 0x4d495252), partition 1 at sector 2048, 64 MiB,
  type 0x0c, bootable, FAT32 label `BOOT` (`mkfs.fat --invariant`), holding the two files.

**Boot path: SPL-only**, as PLAN.md §6 asks. The pinned v2026.10 already has everything on
(`CONFIG_SPL_LOAD_FIT`, `CONFIG_SPL_FPGA`, `CONFIG_SPL_FS_FAT`, `CONFIG_ARCH_EARLY_INIT_R`
registering the xc7z020 in the SPL), so no `uboot.fragment` changes were needed; the SPL
expects `u-boot.img` (`CONFIG_SPL_FS_LOAD_PAYLOAD_NAME`) on FAT partition 1. Findings from the
source (details in boot/README.md):

| Point | Finding (file in `pynq/src/u-boot`) |
|---|---|
| FPGA in the FIT | `spl_load_simple_fit()` handles an `fpga` image either via the configuration's `fpga` property (deprecated, warns) or as a `loadables` entry (used here); it must have a `load` address; `fpga_load()` → `zynq_load()` (`common/spl/spl_fit.c`) |
| Bitstream format | `zynq_load()` rejects a `.bit` header ("Bitstream is not validated yet"): the data must begin with the dummy/bus-width/sync words, either byte order, above 1 MB (`drivers/fpga/zynqpl.c`). Hence `bit2bin.py` (byte-swapped like bootgen, so no in-place swap) |
| Hashes | not checked by the SPL (`CONFIG_SPL_FIT_SIGNATURE` off); crc32 nodes verified with `dumpimage` |
| os = u-boot | the SPL copies its DTB to just after pump.bin (inside pump's BSS, cleared by pump): harmless |
| Caches | SPL D-cache off (`CONFIG_SPL_SYS_DCACHE_OFF`): pump's "clean in DDR" entry contract holds |
| Before the jump | `ps7_post_config()` (level shifters) in `spl_board_prepare_for_boot()` |
| boot.bin header | width 0xAA995566, `XNLX`, offset 0x8c0, load/exec 0, checksum OK; the length field (0x1f530) is the whole file incl. header, 0x8c0 more than the SPL data: upstream `tools/zynqimage.c` behaviour, booted this way in audio-mechanic; under the 192 KB OCM limit |

Offline checks (in the script output): boot header and checksum; `dumpimage -l` of the FIT,
pump and bitstream extracted back with `dumpimage -p` and compared byte for byte; `fdisk -l`
(one 64M W95 FAT32 (LBA) partition, bootable); `mdir` and `fsck.fat -n` of the partition;
`boot.bin` copied back out of `sd.img` and compared.

Card writing (user only) and the boot test: boot/README.md. **Hardware pending.**


## JTAG bring-up from this repo on the board (2026-12-10)

Run by the user with JP4 = JTAG, USB on PROG/UART (H1 of
`docs/prompts/orchestrate-phases-0-5.md`), using the prebuilt
`ps7_gate_top.bit`, `memtest.bin` and U-Boot v2026.10:

| Step | Result |
|---|---|
| `jtag/bringup.sh scan` | pass (xc7z020 + ARM DAP; user-reported) |
| `jtag/bringup.sh gate` | GATE PASS (user-reported) |
| `jtag/bringup.sh ddr 1` | MEMTEST PASS, all 512 MB, one pass (user-reported) |
| `jtag/bringup.sh spl` | pass: SPL → U-Boot proper → `Zynq>` |
| `jtag/bringup.sh ddr 20` (soak) | not yet run |

`bringup.sh spl` itself only prints the JTAG side (`SPL loaded, first word
0xEA00000F`, `CPU0 stopped: pc 0x04000000` = the SPL ran ps7_init and
reached the parked `b .`, `U-Boot proper started at 0x04000000`); the boot
shows on UART0. The `Zynq>` prompt appears only after autoboot gives up:
with no SD card and no Ethernet, `distro_bootcmd` falls through to network
boot, which takes minutes. Press a key at `Hit any key to stop autoboot`
(needs an interactive terminal, e.g. `screen /dev/ttyUSB1 115200`;
`serialsh.py watch` only listens). Console log:

```
U-Boot SPL 2026.10 (Dec 10 2026 - 22:45:38 -0800)
Silicon version:        3
Trying to boot from RAM

U-Boot 2026.10 (Dec 10 2026 - 22:45:38 -0800)

CPU:   Zynq 7z020
Silicon: v3.1
Model: Digilent PYNQ-Z1
DRAM:  ECC disabled 512 MiB
Core:  20 devices, 15 uclasses, devicetree: board
Flash: 0 Bytes
NAND:  0 MiB
MMC:   mmc@e0100000: 0
Loading Environment from nowhere... OK
In:    serial@e0000000
Out:   serial@e0000000
Err:   serial@e0000000
Net:   No ethernet found.
gpio: pin 46 (gpio 46) value is 0
gpio: pin 46 (gpio 46) value is 1
Failed to load 'mirror.bit'
Hit any key to stop autoboot: 0
Zynq>
```

Expected in that log: `No ethernet found` (GEM0 is not enabled in the
device tree until Phase 0 §5 finds the PHY settings), `Failed to load
'mirror.bit'` (no SD card; PREBOOT skips it), the MIO 46 USB PHY reset
pulse from PREBOOT.

## sw/pump on the board over JTAG (2026-12-10)

`jtag/bringup.sh pump` and `jtag/bringup.sh pump spl` both start pump; all
self-tests pass. Console (`screen /dev/ttyUSB1 115200`):

```
hello
pump a88439d4ac72-dirty (built 2026-12-11T07:15Z)
  CPU 650 MHz (ARM PLL 1300, DDR PLL 1050, IO PLL 1000 MHz), CPU_3x2x 325 MHz
  UART0 ref 100 MHz, 115207 baud (CD 124, BDIV 6)
  IDCODE 0x23727093, silicon rev field 3
  image 0x4000000-0x4019800, SCTLR 0x08c5187d, L2 on, OCM_CFG 0x1f, SCU filter 0x00000000
  cache maintenance self-test: PASS (0 words wrong)
  1000 ms by the global timer = 1000 private-timer ticks (1000 Hz): PASS
  UART0 receiver, internal loopback: PASS; CR 0x114 MR 0x020 MIO14 0x16e1 MIO15 0x16e0 UART_RST 0x0
ready: characters typed here are echoed; uptime every 10 s
as
uptime 11 s, ticks 11019, spurious IRQs 0, rx 3 bytes (SR 0x00a ISR 0x0c1a)
uptime 21 s, ticks 21019, spurious IRQs 0, rx 3 bytes (SR 0x00a ISR 0x0c1a)
asuptime 31 s, ticks 31019, spurious IRQs 0, rx 5 bytes (SR 0x00a ISR 0x0c1a)
asdasdasdasdasduptime 41 s, ticks 41019, spurious IRQs 0, rx 20 bytes (SR 0x00a ISR 0x0c1a)
```

- An earlier run seemed to show no echo. The receiver diagnostics added
  for it (internal-loopback test at start-up, `rx` byte count and UART0
  SR/ISR in the heartbeat) show the receive path works: `screen` does no
  local echo, so the typed `as`/`asd…` above is pump's echo, and the
  count matches the keys typed (Enter included). No overflow, framing or
  parity bits in ISR. The diagnostics stay in pump.
- SCTLR 0x08c5187d (the README predicted 0x00c5187d; bit 27 is SCTLR.NMFI,
  read-only and set by the core's configuration).
- The JTAG loader printed `Error: Target ahb doesn't support
  checksum_memory`: `verify_image` is not available on the AHB-AP target.
  Harmless (inside `catch`); removed from `jtag/pump.tcl`.

## sw/pump Gigabit Ethernet, B3/B4 (2026-12-11, code and host tests; not yet run on the board)

GEM0 + RTL8211E driver, ARP/ICMP, the UDP control port and a zero-copy UDP stream in `sw/pump`
([README "Networking"](../../sw/pump/README.md#networking), protocol draft in
[docs/protocol.md](../protocol.md)). No vendor BSP or Xilinx driver code; register maps from
UG585, the statistics offsets as in Linux's macb.h.

| Item | Choice |
|---|---|
| Interrupts | none: everything polled from the main loop (RX ≤ 32 frames per pass, TX retire, stream, 1 ms housekeeping). GEM0 IRQ 54 is a follow-up if the CPU gets other work |
| Descriptors | 32-bit GEM descriptors in a 1 MB section at 0x00100000 mapped normal **non-cacheable** (an 8-byte descriptor shares a cache line with three others: maintenance by range would clobber the GEM's write-backs); RX 128 / TX 512, wrap bit on the last, one TX slot kept empty |
| Buffers | cached; RX invalidated before reading, TX and the pattern cleaned before the kick |
| TX | scatter-gather: header buffer (Eth/IP/UDP + 16-byte test header, 58 B) + a descriptor straight into a 1 MB DDR pattern; first descriptor's USED cleared last; one TSTART per ≤ 64 frames; idle-with-pending re-kick; ring reset after an AHB error/underrun |
| Checksums | GEM TX offload for IPv4 + UDP (UDP field left 0, as Linux's macb does for Zynq); RX offload on; the CPU checks again and does ICMP |
| Link speed | GEM0_CLK_CTRL divisors from the IO PLL per negotiated speed (125 MHz = 8×1 as ps7_init, 25 MHz = 40×1, 2.5 MHz = 50×8) + net_cfg speed/duplex from the RTL8211E's PHYSR |
| RGMII delays | default both (= `rgmii-id`), run-time `delay strap\|none\|tx\|rx\|both` (RTL8211E ext page 0xA4 reg 28, as U-Boot/Linux drivers) |
| PHY | reset MIO 9 (the pin ps7_init's ENET0 RESET pulses), MDIO scan 0-31, autoneg 1000/100/10 |
| MAC | QSPI OTP 0x20 (Spansion S25FL-S only; RDID + OTPR, read-only) → LAA hashed from the S25FL-S factory random number → fixed 02:5a:31:00:00:01. Device DNA: needs a PL design, not readable from the PS |
| Keepalive | 5 s without any datagram from the streaming peer's IP stops the stream; clients send one per second |
| Jumbo frames | not supported by the Zynq-7000 GEM: 1472-byte UDP payload maximum |

Build and host test:

- `make pump`: warning-free (`-Wall -Wextra`), `pump.bin` 36628 bytes; image incl. BSS, MMU
  table and stacks 0x04000000-0x04025800 (the network memory is outside it, 0x00100000-0x004FFFFF).
- `make pump-test`: 177 checks, 0 failures. ARP reply/request, ICMP echo reply (also to a
  padded frame), the control-port reply (software and offload checksum variants) and the stream
  datagram's headers + software UDP checksum are compared byte for byte with frames built
  independently by `sw/pump/test/gen_vectors.py`; the drop paths (bad IP/ICMP/UDP checksums,
  fragments, other IPs, broadcast ping, IPv6, TCP, closed port, short frame) and their
  counters; the control protocol (replies, errors, restart, 5 s keepalive timeout including
  across the 32-bit ms wrap); ring/descriptor math; MII/PHYSR decoding and the delay register;
  GEM clock divisors; parsers; the LAA derivation (vs Python FNV-1a). The checks were seen to
  fail on corrupted reference vectors.
- `tools/pumpctl.py run` and `tools/udprecv.py` were exercised on this VM against a local fake
  board (Python, loopback): loss (1 in 1000 dropped) and a corrupted payload byte are detected.
- `boot/dts/zynq-pynq-z1.dts`: GEM0 enabled, `phy-mode = "rgmii-id"`, no phy-handle (U-Boot
  then scans MDIO for the PHY), marked to be confirmed; `make uboot` builds (SPL 126062 B, `u-boot-dtb.bin` 1087520 B) and the DTB has `ethernet@e000b000` okay with `phy-mode = "rgmii-id"`.

**Hardware pending:** the whole procedure (link, delays, ping, throughput, control port) is in
[sw/pump/README.md](../../sw/pump/README.md), "Networking on the board".

## Ethernet on the board: UDP throughput (2026-12-11)

The link comes up on the board (user-reported; the PHY address and the
working RGMII delay setting are still to be recorded). `tput` to
`tools/udprecv.py` on this dev VM (direct cable, NIC `ens7` passed
through to the qube):

```
   0.5 s    523.7 Mb/s    44467 dgram/s  lost 67
   1.5 s    957.0 Mb/s    81270 dgram/s  lost 6
   2.5 s    957.0 Mb/s    81265 dgram/s  lost 7
   3.5 s .. 9.6 s  953.9-959.2 Mb/s      lost 0
received 812909 datagrams, 1196602048 payload bytes in 10.003 s = 957.0 Mb/s UDP payload;
expected 812989, lost 80 (0.0098 %), late 0, duplicate 0, bad magic 0, bad payload 0; sizes [1472]
```

- 957 Mb/s is gigabit line rate for 1472-byte payloads: the ≥ 900 Mb/s
  target is met, from DDR, zero-copy, with checksum offload.
- **The qube's firewall dropped the stream at first** (Qubes `input`
  policy drop; ~1.6 M packets counted). Allowed with
  `nft add rule ip qubes custom-input iifname "ens7" ip saddr 192.168.1.254 udp dport 5004 counter accept`,
  a runtime rule; to keep it across reboots it goes in
  `/rw/config/qubes-firewall-user-script`.
- **The losses are on the PC side.** After the runs: UDP `RcvbufErrors`
  1079 (socket buffer overflows: `net.core.rmem_max` is 4 MB here, so
  udprecv's 32 MB `SO_RCVBUF` request is capped), NIC `missed` 1216 (the
  NIC's RX ring overflowing) and RX `errors` 96 (cumulative over all runs,
  including the RGMII delay experiments, so not attributable to this run).
  All losses came in the first ~2.5 s, while the receiver ramped up.
  Mitigations on the PC: `echo 33554432 | sudo tee /proc/sys/net/core/rmem_max`
  (no `sysctl` binary on this VM), a bigger NIC RX ring (`ethtool -G`), and
  a native receiver (mirrorctl, Rust, `recvmmsg`). Guaranteed delivery
  needs retransmission: see `05-capture-plumbing.md`, "Loss protection".

## Ethernet on the board: PHY, RGMII delays, MAC (2026-12-11)

From pump's `net` output and a delay sweep run from the dev VM (pump's
`delay` command typed into the UART console; 500 pings of 1400 B at 2 ms
from the PC per setting):

- PHY: RTL8211E at **MDIO address 1**; link 1000 Mb/s full duplex.
- MAC: **00:18:3e:02:3c:5b**, the factory MAC from the QSPI OTP (Digilent
  OUI), so the board's flash is an S25FL-S with Digilent's MAC at OTP 0x20.

| `delay` | ext page 0xA4 reg 28 | Ping | Board RX FCS / symbol errors |
|---|---|---|---|
| `both` (default) | 0x3d77 | 500/500 | 0 |
| `strap` | (straps) | 500/500 | 0 |
| `rx` | 0x2d77 | ARP fails | 0 (nothing received) |
| `tx` | | ARP fails | +3 / +3 |
| `none` | | ARP fails | +3 / +3 |

So both internal delays are needed, and the board's straps already
select them. The line-rate UDP run (957 Mb/s, 0 bad payloads) and ping
and `pumpctl.py` (user-reported) all ran with `both`. The PC side's RX
error counter did not move during the sweep.
