# sw/pump: bare-metal application (CPU0)

The ARM side of the mirror (PLAN.md §6): C + `arm-none-eabi-gcc`, no vendor BSP, no Linux.
Phase 0 §5: startup, MMU and caches, GIC, timers, a UART0 command line, and Gigabit Ethernet on
GEM0 (RTL8211E bring-up, ARP, ping, the UDP control port 5000 and a zero-copy UDP stream from
DDR; [docs/protocol.md](../../docs/protocol.md)). The network code is written and host-tested;
**it has not run on the board yet** (procedure: "Networking on the board" below).

```bash
source pynq/env.sh
make pump          # build/pump/pump.elf, pump.bin, pump.map
make pump-test     # host-side unit test: printf vs libc, clocks vs ps7_init, packets vs Python
```

## Files

| File | What |
|---|---|
| `start.S` | Vector table at the entry address; reset: CPU1 parked (`wfe`), MMU/caches off, I-cache/BP/TLB and L1 D invalidated (set/way), VBAR, stacks for FIQ/IRQ/ABT/UND/SVC, VFP/NEON on, BSS cleared, `main`. IRQ entry runs handlers on the SVC stack and saves the caller-saved core + VFP registers. Other exceptions dump registers (`fault_report`) and stop. |
| `pump.ld` | Linker script: DDR at 0x04000000 (below). |
| `cache.c/.h` | OCM remapped high and SCU filter at 0 (DDR visible from 0), flat 1 MB-section table, L1 I/D + branch prediction, PL310 L2. `dcache_clean_range` / `dcache_invalidate_range` / `dcache_flush_range` for DMA buffers (L1 by MVA + L2 by PA; flat map so VA = PA). |
| `gic.c/.h` | GIC distributor + CPU interface, all SPIs to CPU0, `gic_attach(id, fn, arg, prio, edge)`. |
| `timer.c/.h` | Global timer = free-running clock (`timer_now`, `delay_us/ms`); CPU0 private timer = 1 kHz tick IRQ (`ticks`). Both at CPU_3x2x. |
| `clk.c/.h` | Clock frequencies from SLCR register values; UART divisor search. Pure (host-tested). |
| `uart.c/.h` | UART0 (MIO 14/15), polled, 8N1, divisors from the measured UART ref clock; `printf`. In the main loop output goes through an 8 KB RAM buffer (`uart_buffered`) so a status line doesn't stall the network for ~10 ms. |
| `fmt.c/.h` | Tiny printf core (`%d %i %u %x %X %o %p %s %c`, flags, width, precision, `h hh l ll z`). Pure (host-tested). |
| `main.c` | Banner, self-tests, network start-up and glue (GEM ↔ inet ↔ control/stream), the polled main loop, heartbeat. |
| `console.c/.h` | UART command line (`help`). |
| `netmem.h` | DDR addresses of the GEM descriptor rings, buffers and the test pattern. |
| `gem.c/.h` | GEM0 driver: SLCR reset, TX clock divisors per link speed, MAC address, DMA config (checksum offload), RX/TX rings, MDIO, scatter-gather TX, statistics. Polled. |
| `ring.h` | Ring index math and the GEM's 32-bit descriptor bits. Pure. |
| `phy.c/.h` | RTL8211E: reset on MIO 9 (PS GPIO), MDIO scan, RGMII delay register, autonegotiation, link polling. |
| `mii.c/.h` | Clause-22 and RTL8211E register decoding, delay register encoding. Pure. |
| `mac.c/.h` | MAC address: QSPI flash OTP (read-only RDID/OTPR), else derived, else fixed. |
| `inet.c/.h` | Ethernet/ARP/IPv4/ICMP echo/UDP: parsing, replies, header builders, checksums, ARP cache, drop counters. Pure (frames out through a callback). |
| `ctrl.c/.h` | Control protocol on UDP 5000 (`status`, `start [port]`, `stop`, `keepalive`, 5 s timeout). Pure. |
| `stream.c/.h`, `tput.h` | The UDP stream: header buffer + DDR payload descriptor per datagram, rate cap, per-second report; test-datagram layout. |
| `util.c/.h` | Byte order, mem/str helpers, number/IP/MAC parsing and formatting, MAC derivation. Pure. |
| `libc.c` | `memcpy`/`memset`/`memcmp` for code GCC generates (target only). |
| `test/host_test.c`, `test/net_test.c`, `test/gen_vectors.py` | `make pump-test`: the pure files above on the host, packets compared byte for byte with replies built independently in Python. |

Flags: `-mcpu=cortex-a9 -marm -mfpu=neon -mfloat-abi=hard -O2 -ffreestanding -nostdlib
-fno-builtin -fno-delete-null-pointer-checks` (DDR starts at address 0), `-lgcc` for division
(the A9 has no hardware divide).

## Clocks (from the vendored ps7_init, PS_CLK 50 MHz)

Computed at run time from the SLCR registers and printed in the banner:
ARM PLL 1300 MHz → CPU 650 MHz (6:2:1, CPU_3x2x 325 MHz for the timers), DDR PLL 1050 MHz,
IO PLL 1000 MHz → UART ref 100 MHz. 115200 baud = 100 MHz / (CD 124 × (BDIV 6 + 1)) =
115207 baud (+0.006 %), the same divisors ps7_init writes (`0xE0000018` = 0x7C,
`0xE0000034` = 6); the host test checks this. pump re-initialises UART0 itself but relies on
ps7_init for its MIO pins, clock and reset.

## Load and entry address: 0x04000000

pump is linked to run from DDR at **0x04000000**, which is U-Boot's `CONFIG_TEXT_BASE` and
`CONFIG_SYS_UBOOT_START` in our `xilinx_zynq_virt_defconfig` build. Why:

- **JTAG:** any DDR address above 1 MB works whatever the OCM mapping (the first 1 MB is behind
  OCM/the SCU filter until something remaps it), and it is the same address as the SPL route.
- **U-Boot SPL, JTAG mode:** the SPL "boots from RAM" and, with no image header there, jumps to
  `CONFIG_TEXT_BASE` as a raw U-Boot (`jtag/spl.tcl`). Putting pump.bin there instead of
  u-boot-dtb.bin runs it straight after the SPL's ps7_init.
- **U-Boot SPL, SD:** the SPL loads `u-boot.img` from FAT and places a raw or FIT "U-Boot"
  payload at 0x04000000. A FIT with pump as the U-Boot image (load = entry = 0x04000000) plus
  the bitstream as an `fpga` image (`CONFIG_SPL_FPGA=y` is already on) is the SPL-only path
  Phase 0 §4 asks for. (The raw-image fallback assumes 200 KB and errors on a shorter FAT
  file, so use the FIT.)
- **U-Boot proper:** it relocates itself to the top of DDR, so 0x04000000 is free afterwards:
  `fatload mmc 0:1 0x04000000 pump.bin; dcache flush; dcache off; go 0x04000000`.

Entry contract: CPU0, privileged mode, MMU off, the image clean in DDR (no dirty cache lines
over it), ps7_init done (MIO, PLLs, DDR, UART0 clock). pump turns off and invalidates (does not
write back) whatever L1/L2 state it finds.

## Memory map

| Address | What |
|---|---|
| 0x00000000-0x000FFFFF | DDR. Hidden behind OCM / the SCU filter at reset; pump sets `OCM_CFG` = 0x1F and SCU filter start = 0 (as U-Boot's `arch_cpu_init`), after which it is plain DDR. |
| 0x00100000-0x001FFFFF | GEM descriptor rings (RX 128 at 0x00100000, TX 512 at 0x00101000): this 1 MB section is mapped **normal non-cacheable** (`netmem.h`). |
| 0x00200000-0x0022FFFF | GEM RX buffers, 128 × 1536 B (cached, invalidated before reading). |
| 0x00300000-0x003BFFFF | GEM TX buffers, 512 × 1536 B, one per TX descriptor slot: a datagram's headers or a whole reply frame (cached, cleaned before the kick). |
| 0x00400000-0x004FFFFF | Test-stream pattern, 1 MB (written once, cleaned to DDR). |
| 0x00500000-0x03FFFFFF | DDR, free. |
| **0x04000000-0x04FFFFFF** | **pump**: `.text` (vectors first), `.rodata`, `.data`, `.bss`, MMU table (`.ttb`, 16 KB aligned), stacks (SVC 64 KB, IRQ 1 KB, FIQ 1 KB, ABT 2 KB, UND 2 KB). ~100 KB used now. |
| 0x05000000-0x0FFFFFFF | DDR, free. |
| 0x10000000-0x1FFFFFFF | DDR. 0x10000000 is U-Boot's FIT / bitstream staging area (`CONFIG_SPL_LOAD_FIT_ADDRESS`, PREBOOT `mirror.bit`); free once pump runs. PL capture rings go here later. |
| 0x40000000-0xBFFFFFFF | PL (M_AXI_GP0/GP1): strongly ordered, execute-never. **Not touched** by pump yet (never before ps7_init + post_config with the PL loaded: `docs/board/pynq-z1.md`). |
| 0xE0000000-0xE02FFFFF | IOP (UART0 0xE0000000, GEM0 0xE000B000, SD0 0xE0100000, ...): device, XN. |
| 0xE1000000-0xE5FFFFFF | SMC: device, XN. |
| 0xF8000000-0xF8FFFFFF | SLCR, PS system registers, CPU private (SCU, GIC 0xF8F00100/0xF8F01000, global timer 0xF8F00200, private timer 0xF8F00600, PL310 0xF8F02000): device, XN. |
| 0xFC000000-0xFDFFFFFF | QSPI linear: device, XN. |
| 0xFFFC0000-0xFFFFFFFF | OCM, all 256 KB high: normal non-cacheable. CPU1 parks at 0xFFFFF000 (`cpu1_park`) or in the boot ROM loop near 0xFFFFFE00. |
| everything else | translation fault |

DDR is normal write-back write-allocate, non-shareable; ACTLR.SMP stays 0 (one core, no ACP).
DMA coherency is by explicit `dcache_*_range` calls; keep DMA buffers 32-byte aligned. The
exception is the descriptor section at 0x00100000 (above).

## Running it over JTAG

Board in JTAG boot mode (JP4), micro-USB on PROG/UART. In one terminal:

```bash
python3 tools/serialsh.py watch 60        # UART0 on /dev/ttyUSB1, 115200 8N1
```

In another:

```bash
jtag/bringup.sh pump        # OpenOCD: cpu1_park, ps7_init with DDR, load pump.bin at 0x04000000, cpu_clean, jump
jtag/bringup.sh pump spl    # or: U-Boot SPL runs ps7_init and parks at 0x04000000; pump.bin is loaded there
```

On the UART (measured on the board 2026-12-10 with the skeleton, before networking; the build
id and date vary; the image now ends higher, and a `network:` section, the `ready: ping ...`
line and a `net:` heartbeat line follow: "Networking on the board" below):

```
hello
pump <git describe> (built <UTC date>)
  CPU 650 MHz (ARM PLL 1300, DDR PLL 1050, IO PLL 1000 MHz), CPU_3x2x 325 MHz
  UART0 ref 100 MHz, 115207 baud (CD 124, BDIV 6)
  IDCODE 0x23727093, silicon rev field 3
  image 0x4000000-0x4019800, SCTLR 0x08c5187d, L2 on, OCM_CFG 0x1f, SCU filter 0x00000000
  cache maintenance self-test: PASS (0 words wrong)
  1000 ms by the global timer = 1000 private-timer ticks (1000 Hz): PASS
  UART0 receiver, internal loopback: PASS; CR 0x114 MR 0x020 MIO14 0x16e1 MIO15 0x16e0 UART_RST 0x0
ready: characters typed here are echoed; uptime every 10 s
uptime 11 s, ticks 11019, spurious IRQs 0, rx 3 bytes (SR 0x00a ISR 0x0c1a)
```

`serialsh.py watch` only listens; to type commands, use an interactive terminal such as
`screen /dev/ttyUSB1 115200` (exit: Ctrl-a k y). `screen` does no local echo, so the
characters that appear are pump's echo (now a command line: Enter runs it); the `rx` count in the heartbeat counts what pump
received. The heartbeat's ISR is UART0's raw interrupt status: 0x20 RX overflow, 0x40
framing error, 0x80 parity error would show receive problems.

## From SD (Phase 0 §4)

`make sdimage` builds `build/sdimage/sd.img` and the loose `boot.bin` + `u-boot.img`:
`u-boot.img` is a FIT with pump.bin as the U-Boot firmware (load = entry = 0x04000000) and the
PL bitstream as an `fpga` loadable, so the SPL configures the PL and jumps to pump with no
U-Boot proper. Card writing, expected output and the U-Boot-proper fallback:
[boot/README.md](../../boot/README.md). Not yet run on the board.

## Networking

Design choices (Phase 0 §5, B3/B4):

- **Polled, no interrupts.** The main loop polls the RX ring (up to 32 frames per pass), retires
  sent TX frames, feeds the stream, and every 1 ms runs timers: control keepalive check, GEM
  statistics (100 ms), PHY link (250 ms). The A9 has nothing else to do, polling has no IRQ
  entry cost per packet, and it keeps the code single-threaded. GEM0's interrupt (ID 54) can be
  added later through `gic_attach` if the CPU gets other work.
- **Descriptors in uncached memory, buffers cached.** A GEM descriptor is 8 bytes, a cache line
  32: cleaning or invalidating one descriptor's line would overwrite or drop the GEM's
  write-back to its neighbours. So the descriptor section is normal non-cacheable (barriers
  only); RX buffers are invalidated before reading, TX buffers and the pattern are cleaned
  before the GEM reads them. 32-bit descriptors (Zynq-7000 GEM), wrap bit on the last of each
  ring, one TX slot always empty.
- **TX scatter-gather, zero copy.** A stream datagram is two descriptors: the slot's own buffer
  (Eth + IPv4 + UDP + 16-byte test header, built by the CPU, 58 bytes) and the payload straight
  from DDR. The first descriptor's USED bit is cleared last, so the running GEM never starts a
  half-written frame; one `TSTART` per batch of up to 64 frames; a stalled transmitter
  (frames queued, `tx_go` low) is kicked again; an AHB error/underrun resets the TX ring.
- **Checksum offload** (`dma_cfg` bit 11): the GEM inserts IPv4 header and UDP checksums
  (full 4 KB TX packet buffer, store-and-forward). The UDP checksum field is left 0 for it
  (Linux's macb does the same: Zynq computes wrong checksums otherwise for tiny datagrams).
  ICMP/ARP are checksummed by the CPU. RX checksum offload is on too (the GEM drops bad
  frames); pump checks again in software. `csum off` on the UART turns TX offload off (then
  replies get software UDP checksums and the stream sends checksum 0).
- **No jumbo frames:** the Zynq-7000 GEM doesn't support them (net_cfg bit 3 is reserved;
  Linux's macb has no jumbo capability for `zynq`, only for ZynqMP). Frames are ≤ 1514 B; the
  test stream's maximum is 1472 bytes of UDP payload (~957 Mb/s at line rate).
- **Link speed:** on every link change the GEM TX clock is set to 125/25/2.5 MHz
  (GEM0_CLK_CTRL divisors from the IO PLL: 8×1, 40×1, 50×8; ps7_init leaves 8×1 = 125 MHz) and
  `net_cfg` gigabit/100/duplex bits follow the PHY's PHYSR register. The RX clock comes from
  the PHY (GEM0_RCLK_CTRL = MIO).
- **RGMII delays:** the MIO pins add none, so the RTL8211E must delay both RXC and TXC.
  Default `both` (= DT `rgmii-id`; compile-time `-DPUMP_RGMII_DELAY=DLY_xxx`), switchable at
  run time with `delay strap|none|tx|rx|both`. It writes extension page 0xA4 register 28
  (bit 13 = use bits 12/11 instead of the strap pins), the register U-Boot's and Linux's
  RTL8211E drivers use; not in the public datasheet. `strap` hands control back to the
  RXDLY/TXDLY pins.
- **PHY:** reset on MIO 9 (active low, PS GPIO bank 0; it is the pin ps7_init's "ENET0 RESET"
  block pulses), INTB on MIO 10 (read only). MDIO 0-31 is scanned at start; the RTL8211E's ID
  is 0x001CC915; a non-zero address is preferred (Realtek PHYs may also answer at 0).
  Advertises 1000/100/10 full and half. MDC = CPU_1x / 48 = 2.26 MHz.
- **MAC address** (printed at start, `mac` command): the QSPI flash's OTP at 0x20 if it holds
  a valid unicast address (Digilent's factory MAC on its Spansion S25FL-S boards), otherwise a
  locally administered address hashed from the S25FL-S's factory 128-bit random number (OTP
  0x00-0x0F, unique per chip, so stable per board), otherwise 02:5a:31:00:00:01
  (`-DPUMP_MAC_FIXED`). The flash is only sent RDID (0x9F) and, if it identifies as an
  S25FL-S, OTPR (0x4B), in I/O mode with the controller's previous state restored: nothing
  that writes. The device DNA that PLAN.md §6 names is a PL feature (DNA_PORT or JTAG); the
  PS can't read it without a PL design.
- **IP:** 192.168.1.254/24 compiled in (`app.h`). ARP replies and a cache of 8 entries
  (5 min); senders on the subnet are learned from their IP frames. Control on UDP 5000 and
  UDP echo on port 7 ([docs/protocol.md](../../docs/protocol.md)).

### UART commands

`screen /dev/ttyUSB1 115200` (exit: Ctrl-a k y), then type `help`:

| Command | What |
|---|---|
| `net` | MAC/IP/link, rx/tx/drop counters, GEM software and hardware statistics, status events, key registers, ARP cache, stream state |
| `phy` | MDIO scan 0-31 (each answering ID) and a page-0 register dump, the delay register, MIO 10 |
| `mdio <addr> <reg> [val]` | raw clause-22 read or write |
| `delay [strap\|none\|tx\|rx\|both]` | set the RTL8211E RGMII delays and restart autonegotiation; no argument shows them |
| `an` | restart autonegotiation |
| `phyreset` | PHY hardware reset, scan, configure (applies the last `delay` choice after the reset) |
| `tput <ip> [port] [s] [mbps] [len]` | stream test datagrams to ip:port (default 5004) for s seconds (10; 0 = until `stop`), optionally capped at mbps of UDP payload, len bytes each (1472) |
| `stop` | stop the stream |
| `csum [on\|off]` | GEM TX checksum offload |
| `mac` | MAC source, QSPI JEDEC ID, OTP bytes |

The heartbeat (every 10 s) adds a `net:` line: link, rx/tx frames, drops, GEM FCS/resource/
overrun errors.

### Networking on the board (hardware procedure)

**Cable and PC.** Connect the board's RJ45 Ethernet jack straight to a PC NIC with a
normal patch cable (the RTL8211E does auto-MDIX). The PC needs an address on 192.168.1.0/24 on
that NIC and nothing else on that subnet, e.g.
`sudo ip addr add 192.168.1.10/24 dev <nic>; sudo ip link set <nic> up`. The tools
(`tools/udprecv.py`, `tools/pumpctl.py`, Python stdlib only) must run on the machine (or VM)
that owns that NIC: on this Qubes setup that means a qube the NIC is attached to, or the
recording PC with the two tools copied over. A NAT'd VM won't receive the board's ARP or the
stream. For the throughput test raise the socket buffer limit once:
`sudo sysctl -w net.core.rmem_max=33554432`.

**Steps** (JP4 = JTAG, USB on PROG/UART):

1. `make pump && jtag/bringup.sh pump`; console in another terminal: `screen /dev/ttyUSB1 115200`.
   Expect the usual banner and self-tests, then `network:` with the QSPI JEDEC ID, the MAC and
   its source, `GEM0 module id 0x00020118`-ish, `GEM0_CLK_CTRL 0x00100801`, `MDC 2257 kHz`, the
   MDIO scan (`1:0x001cc915(RTL8211E)` or similar), the delay register, and within ~3 s
   `link up: 1000 Mb/s full duplex; GEM TX clock 125000000 Hz ...`.
2. `ping -c 20 192.168.1.254` on the PC; `arp -n` / `ip neigh` shows the board's MAC. On the
   UART, `net`: `ping` and `arp` counts rise, `fcs 0`.
3. If the link comes up but ping fails, or `net` shows FCS/symbol/alignment errors or
   `ping`/`arp` counts stay 0: try the delays, each followed by a ping:
   `delay both`, `delay rx`, `delay tx`, `delay none`, `delay strap` (if a setting seems to
   have no effect, `phyreset` after it). Note which work.
4. UDP echo (checks RX + TX checksum offload): `echo hello | nc -u -w1 192.168.1.254 7`.
5. Throughput, UART-started: on the PC `python3 tools/udprecv.py --port 5004`, on the UART
   `tput 192.168.1.10 5004 10`. Also `tput 192.168.1.10 5004 10 500` (500 Mb/s cap) and
   `csum off` + `tput ...` + `csum on`.
6. Control port: `python3 tools/pumpctl.py status`, then `python3 tools/pumpctl.py run
   --seconds 20`; then `python3 tools/pumpctl.py start` and Ctrl-C it after a few seconds; and
   the keepalive timeout: `python3 tools/pumpctl.py send 'start'` alone, the UART should print
   `stream stopped (keepalive timeout)` about 5 s later.
7. Optional, U-Boot's view with the new DT: `make uboot && jtag/bringup.sh spl`, stop autoboot,
   then `setenv ipaddr 192.168.1.254; setenv serverip 192.168.1.10; ping 192.168.1.10`.

**Send back:** the UART log from the banner to `link up` (network section, MDIO scan, delay
register), the ping summary, which delay settings work, `net` after the ping and after the
throughput runs, the `udprecv.py`/`pumpctl.py run` summaries (Mb/s, lost, bad payload) with
`netstat -su` before/after, and the `mac` output.
