# sw/pump: bare-metal application (CPU0)

The ARM side of the mirror (PLAN.md §6): C + `arm-none-eabi-gcc`, no vendor BSP, no Linux.
Phase 0 §5: startup, MMU and caches, GIC, timers, a UART0 command line, and Gigabit Ethernet on
GEM0 (RTL8211E bring-up, ARP, ping, the UDP control port 5000 and a zero-copy UDP stream from
DDR; [docs/protocol.md](../../docs/protocol.md)). The network code is written and host-tested;
**it has not run on the board yet** (procedure: "Networking on the board" below).

```bash
source pynq/env.sh
make pump          # build/pump/pump.elf, pump.bin, pump.map
make pump-test     # host tests: printf vs libc, clocks vs ps7_init, packets vs Python, TS/302M vs
                   # a Python model and ffmpeg, rtx, UDP loopback of both stream formats
```

Phase 5 (F2/F3) added the MPEG-TS stream: SMPTE 302M audio, constant-rate TS with PCR, plain
`ts` and retransmission `rtx` formats, `set`/`nack` on the control port, and a synthetic
audio source; "MPEG-TS stream" below. Host-tested; board procedure
`tools/p5_board_test.sh`.

Phase 7 added the PS side of mode A: SPS/PPS/AUD, rate control, H.264 in the TS, the
encoder HAL against the DRAFT [docs/encoder-interface.md](../../docs/encoder-interface.md);
"Mode A (Phase 7)" below. Host-tested with a model of the PL encoder; not on the board (no
encoder bitstream yet).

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
| `ctrl.c/.h` | Control protocol on UDP 5000 (`status`, `set`, `start [port] [format]`, `stop`, `keepalive`, `nack`, 5 s timeout); the settings. Pure. |
| `stream.c/.h`, `tput.h` | The Phase 0 test stream (`tput`, `start test`): header buffer + DDR payload descriptor per datagram, rate cap, per-second report; test-datagram layout. |
| `ts.c/.h` | MPEG-TS packets: CRC-32, PAT, PMT (302M stream, PMAI rate descriptor), PES header, PCR/PTS fields, packetization with stuffing, null and PCR-only packets. Pure. |
| `s302m.c/.h` | SMPTE 302M packing of the audio FIFO's sample words (24-bit, V/U/C/F). Pure. |
| `mux.c/.h` | The TS multiplexer: PSI/PCR scheduling, one PES per audio block, silence PES while the source has no audio (mode A), constant-rate packet clock, null padding, counters. Pure. |
| `rtx.c/.h` | rtx header, window (sequence → DDR slot), NACK range queue, re-send rate limit. Pure. |
| `tss.c/.h` | Stream engine: mux → DDR slots → send (prefix + slot), re-sends; hardware behind callbacks. Pure. |
| `synth.c/.h` | Synthetic audio source writing the PL's ring format and index (gen_pcm_test.py's PCM); mute windows for tests; the channel-status/word helpers the silence uses. Pure. |
| `capture.c/.h` | Audio source backends: PL capture engine (`capture_regs.h`, F1) or synthetic; cache invalidation, release, PL PTS clock tracking (PTS register + blocks). Host-built with `PUMP_HOST` (synthetic only). |
| `capture_regs.h` | PL capture engine register map (owned by F1, docs/capture-interface.md). |
| `tsnet.c/.h` | The MPEG-TS stream on GEM0: slots in DDR, GEM descriptors, control-port glue, status; mode A start-up. |
| `h264hdr.c/.h` | SPS/PPS (VUI: range, BT.709, chroma location) and AUD, byte-identical to `sim/hardh264/h264hdr.py`. Pure. |
| `rc.c/.h` | Frame-level rate control (integer Q8 model, virtual buffer, CBR/VBR, frame cap, scene-cut guard). Pure. |
| `venc.c/.h` | Mode A on the PS: encoder index → rate control → next QP; access units (with SPS/PPS before IDRs) to the mux; `struct venc_hal`. Pure. |
| `venc_pl.c/.h`, `venc_regs.h` | The HAL on the PL encoder's registers (DRAFT interface). Target only, not run yet. |
| `util.c/.h` | Byte order, mem/str helpers, number/IP/MAC parsing and formatting, MAC derivation. Pure. |
| `libc.c` | `memcpy`/`memset`/`memcmp` for code GCC generates (target only). |
| `test/host_test.c`, `test/net_test.c`, `test/gen_vectors.py` | `make pump-test`: the pure files above on the host, packets compared byte for byte with replies built independently in Python. |
| `test/ts_test.c`, `test/ts_model.py` | TS/PES/PCR/302M bytes vs an independent Python model (itself checked against ffmpeg's s302m encoder), mux, rtx, synthetic source. |
| `test/pumphost.c` | The stream side built for the host: `file` (TS to a file, simulated clock) and `udp` (control port + stream over sockets, injected loss); `--mute`/`--silence` for the no-audio cases. |
| `test/check_ts.py` | TS checker from the specs: structure, CC, PSI CRC, PCR interval and constant rate, PTS − PCR, 302M decode vs the synthetic PCM, silence PES (`--mute`), ffprobe/ffmpeg decode; mode A: AUD, SPS/PPS before IDRs, RAI on IDRs only, PTS order, AU complete before its PTS, the decode vs per-frame MD5s. |
| `test/video_test.c` | Mode A: SPS/PPS/AUD and the video PMT/PES/TS packets vs the Python models, VBR null dropping, the rate control on a synthetic encoder, venc on a scripted HAL. |
| `test/rc_trace.py`, `test/data/` | The 1080p bit-count trace of the Verilator core for `pumphost --trace` (`rc_trace_1080p.txt`), a 40-frame 320×180 NAL stream of the core with the MD5s of its reconstruction (`core_320x192_q32.*`). |
| `test/loopback.sh` | pumphost + `tools/pumpctl.py` over UDP loopback: rtx with 1-2 % loss must deliver 100 %; ts with loss decodes with gaps. |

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
| 0x05000000-0x05FFFFFF | DDR, free. |
| 0x06000000-0x09EFFFFF | Stream datagram slots: 49152 × 1344 B (1316 B of TS each, cleaned before the GEM reads them); the rtx window (`netmem.h`). |
| 0x0A000000-0x0A0FFFFF | Audio ring, 1 MiB: written by the PL over S_AXI_HP0 (invalidated before reading) or by the synthetic source (cleaned after writing). |
| 0x0A100000-0x0A7FFFFF | DDR, free. |
| 0x0A800000-0x0AFFFFFF | Mode A reference frames, 2 x 4 MiB, MB-tiled: written and read by the PL encoder only (S_AXI_HP3 / HP2; `netmem.h` `ENC_REF_BASE_ADDR`, docs/encoder-interface.md). The CPU never touches them. |
| 0x0B000000-0x0BFFFFFF | H.264 NAL ring, 16 MiB, written by the PL encoder (mode A, S_AXI_HP2, `netmem.h`; invalidated before reading). |
| 0x0C000000-0x0DFFFFFF | DDR, free; scratch for the UART `copybw` measurement only. |
| 0x0E000000-0x0EBFFFFF | Mode A input frames, 3 x 4 MiB, MB-tiled: written by the PL's video front end (S_AXI_HP1), read by the encoder's feeder (S_AXI_HP3; `ENC_IN_BASE_ADDR`). The CPU never touches them. |
| 0x0EC00000-0x0FFFFFFF | DDR, free. |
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
- **IP:** 192.168.2.254/24 compiled in (`app.h`). ARP replies and a cache of 8 entries
  (5 min); senders on the subnet are learned from their IP frames. Control on UDP 5000 and
  UDP echo on port 7 ([docs/protocol.md](../../docs/protocol.md)).

### MPEG-TS stream (Phase 5, F2/F3)

`start [port] [ts|rtx]` on the control port (docs/protocol.md) starts the audio-only MPEG-TS
stream; `tsnet.c` runs it from the main loop:

- **Source** (`capture.c`): `set source=synth` (default) or `pl`. The synthetic source
  (`synth.c`) writes the audio ring at 0x0A000000 in exactly the PL's format (header word +
  192 sample words per 4 ms block, wrapping) and keeps an index like the PL's, so everything
  after the ring is the same code for both. The PL backend follows
  docs/capture-interface.md (start: reset, ring base/size, enable; per block: index head,
  invalidate the block's lines, read, `RD_PTR += 8 × length`, pop). It is only selected on
  request, and only after checking that the PL is configured and the level shifters are on,
  because GP0 accesses to a design without the engine hang the CPU. The 90 kHz capture
  clock for the PL source is the ARM timer plus an offset locked to the PL's PTS clock by
  lower bounds: the engine's current-PTS register (`CAP_PTS_LO/HI`, read at the start and
  every 20 ms, so the clock is right also without audio) and each block's end (it is seen
  just after its last sample); the offset follows the largest bound, leaking 1 tick/s for
  crystal drift. The stream starts once the clock is set (at once with the PTS register;
  a design whose register reads 0 waits for the first block, or 200 ms without audio).
- **Mux** (`mux.c`): PAT/PMT every 100 ms, one PES per block with the PL PTS, SMPTE 302M
  packing (`s302m.c`), PCR ≤ ~30 ms apart, null packets to the constant `ts_rate`; PCR =
  packet time − `delay_ms` on the capture clock.
- **Silence** (`mux.c`, mode A): when the source has no audio for 100 ms (an HDMI source
  showing a still image sends none), the mux makes 302M PES of digital silence on the
  audio cadence, PTS continuing the last audio PES; when real audio comes back the gap up
  to its PTS is filled with silence first, so the audio track is continuous (docs/protocol.md
  "Silence"). `pumphost --mute A-B` makes the synthetic source go quiet to test it.
- **Zero-copy:** the CPU builds each datagram's 7 TS packets into a DDR slot (0x06000000,
  49152 × 1344 B), cleans it, and queues two GEM descriptors: the slot's own header buffer
  (Eth + IPv4 + UDP [+ 16-byte rtx header]) and the slot. For **audio the CPU does write the
  payload**: 302M packing changes every sample byte (bit reversal, V/U/C/F interleave), so the
  ring words can't go out as they are; at ~3 Mb/s of TS that is a few % of the CPU. Re-sends
  are zero-copy from the slot. **Video (Phase 7)**: the mux copies the encoder's NAL bytes into the slots too
  (30 MB/s at 240 Mb/s; compressed bytes, never pixels), so the GEM path stays two
  descriptors per datagram and re-sends stay zero-copy from the slots. The alternatives
  (more descriptors per datagram, a PL TS packetizer) and the numbers are in
  docs/phases/07-results.md "Zero-copy"; the choice changes PLAN.md §6's wording and is open
  for the user.
- **rtx** (`rtx.c`): the slots are the retransmission window, 48128 datagrams (2.1 s at
  240 Mb/s of TS); NACKed ranges queue (64 ranges) and go out after the due first sends,
  rate-limited to `rtx_mbps`.
- **Timing:** each `tsnet_poll` sends the datagrams whose time has come (up to 64, as the
  TX ring allows), then re-sends. Scheduling lag shows as `behind_ms`.

### Mode A (Phase 7)

`set mode=a` (with `source=pl`: the mux clock must be the PL's PTS counter) and `start`:
`tsnet_start` probes the encoder (`venc_pl_open`: PL configured, level shifters, MAGIC
"VENC", an input size), derives the TS rate and PCR delay from `bitrate`/`delay_ms`
(`venc_plan`), programs ring, IDR interval and watchdog, and `venc_start` writes the first
QP with a forced IDR before the engine is enabled. Each main-loop pass `venc_poll` reads
finished frames from the index: rate-control update (`rc_update`), the QP for the next
frame to start (`rc_next_qp`, one frame further when the encoder is busy), the access unit
queued for the mux. The mux builds AUD + SPS/PPS (IDR) + slice into PES/TS packets on PID
0x100, copying the NAL bytes from the ring into the datagram slots (compressed bytes only;
"Zero-copy" in docs/phases/07-results.md), then releases the ring bytes. All of it except
`venc_pl.c` runs on the host in `pumphost`, with `hostenc` (a model of the PL encoder:
frame timing, IDR cadence, QP latching, ring, index) fed from a NAL file or a bit-count
trace:

```bash
build/pump/pumphost file out.ts --seconds 5 --video sw/pump/test/data/core_320x192_q32.264 \
    --width 320 --height 180 --bitrate 2000000
python3 sw/pump/test/check_ts.py out.ts --rate 5535478 --ffmpeg --video \
    --video-md5 sw/pump/test/data/core_320x192_q32.md5
build/pump/pumphost file - --seconds 45 --trace sw/pump/test/data/rc_trace_1080p.txt \
    --scenario crowd_run:10,static:5,old_town:10 --bitrate 240000000 --frame-log f.txt
```

#### Retransmission window

| TS rate | window (48128 datagrams) |
|---|---|
| 4 Mb/s (audio only) | 127 s |
| 240 Mb/s (mode A max) | 2.1 s |
| 900 Mb/s | 0.56 s |

Mode B near line rate would want a larger window (more slots: DDR is plentiful) or a
receiver that NACKs within ~0.3 s; revisit in Phase 8.

#### On the board (`tools/p5_board_test.sh`)

From the PC wired to the board (192.168.2.100/24 there, UDP 5004 open inbound), JTAG boot
mode, no bitstream needed: `tools/p5_board_test.sh` builds and loads pump
(`jtag/bringup.sh pump`), logs the UART, waits for the link, and records with the synthetic
source: `ts` and `rtx` at 48 kHz (20 s each), `rtx` with 1 % of datagrams dropped on purpose
by the receiver (exercises NACK and re-send on the real GEM), `rtx` at 44.1 kHz and 40 Mb/s
with 2 % dropped, and the keepalive timeout. Each recording is checked by
`sw/pump/test/check_ts.py --ffmpeg` (ffprobe sees s302m; the decode is bit-exact against
the synthetic PCM) and decoded to a WAV for listening (white noise at −24 dBFS). Results in
`build/p5board/` (`summary.txt`, `*.pc.log`, `*.check.txt`, `uart.log`). By hand:

```bash
python3 tools/pumpctl.py set source=synth synth_fs=48000 ts_rate=4000000
python3 tools/pumpctl.py run --format rtx --seconds 20 --out rec.ts      # --drop 0.01 to test rtx
ffprobe -show_streams rec.ts; ffmpeg -i rec.ts -c:a pcm_s24le rec.wav
python3 sw/pump/test/check_ts.py rec.ts --rate 4000000 --ffmpeg
```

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
| `stop` | stop the stream (test or TS) |
| `ts` | TS stream counters (as `status`) and the audio source's |
| `csum [on\|off]` | GEM TX checksum offload |
| `mac` | MAC source, QSPI JEDEC ID, OTP bytes |
| `copybw` | DDR→DDR copy throughput the way mode A's mux copies NAL bytes (invalidate, 184-byte pieces into slots, clean): MB/s and the CPU share at 30 MB/s (240 Mb/s). Not while streaming. Phase 7 zero-copy decision |

The heartbeat (every 10 s) adds a `net:` line: link, rx/tx frames, drops, GEM FCS/resource/
overrun errors.

### Networking on the board (hardware procedure)

**Cable and PC.** Connect the board's RJ45 Ethernet jack straight to a PC NIC with a
normal patch cable (the RTL8211E does auto-MDIX). The PC needs an address on 192.168.2.0/24 on
that NIC and nothing else on that subnet, e.g.
`sudo ip addr add 192.168.2.100/24 dev <nic>; sudo ip link set <nic> up`. The tools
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
2. `ping -c 20 192.168.2.254` on the PC; `arp -n` / `ip neigh` shows the board's MAC. On the
   UART, `net`: `ping` and `arp` counts rise, `fcs 0`.
3. If the link comes up but ping fails, or `net` shows FCS/symbol/alignment errors or
   `ping`/`arp` counts stay 0: try the delays, each followed by a ping:
   `delay both`, `delay rx`, `delay tx`, `delay none`, `delay strap` (if a setting seems to
   have no effect, `phyreset` after it). Note which work.
4. UDP echo (checks RX + TX checksum offload): `echo hello | nc -u -w1 192.168.2.254 7`.
5. Throughput, UART-started: on the PC `python3 tools/udprecv.py --port 5004`, on the UART
   `tput 192.168.2.100 5004 10`. Also `tput 192.168.2.100 5004 10 500` (500 Mb/s cap) and
   `csum off` + `tput ...` + `csum on`.
6. Control port: `python3 tools/pumpctl.py status`, then `python3 tools/pumpctl.py run
   --seconds 20`; then `python3 tools/pumpctl.py start` and Ctrl-C it after a few seconds; and
   the keepalive timeout: `python3 tools/pumpctl.py send 'start'` alone, the UART should print
   `stream stopped (keepalive timeout)` about 5 s later.
7. Optional, U-Boot's view with the new DT: `make uboot && jtag/bringup.sh spl`, stop autoboot,
   then `setenv ipaddr 192.168.2.254; setenv serverip 192.168.2.100; ping 192.168.2.100`.

**Send back:** the UART log from the banner to `link up` (network section, MDIO scan, delay
register), the ping summary, which delay settings work, `net` after the ping and after the
throughput runs, the `udprecv.py`/`pumpctl.py run` summaries (Mb/s, lost, bad payload) with
`netstat -su` before/after, and the `mac` output.
