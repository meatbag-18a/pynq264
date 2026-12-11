# sw/pump: bare-metal application (CPU0)

The ARM side of the mirror (PLAN.md §6): C + `arm-none-eabi-gcc`, no vendor BSP, no Linux.
So far this is the Phase 0 §5 skeleton: startup, MMU and caches, GIC, timers and a UART0
console. GEM0/UDP comes next.

```bash
source pynq/env.sh
make pump          # build/pump/pump.elf, pump.bin, pump.map
make pump-test     # host-side unit test: printf core vs libc, clock/baud arithmetic vs ps7_init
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
| `uart.c/.h` | UART0 (MIO 14/15), polled, 8N1, divisors from the measured UART ref clock; `printf`. |
| `fmt.c/.h` | Tiny printf core (`%d %i %u %x %X %o %p %s %c`, flags, width, precision, `h hh l ll z`). Pure (host-tested). |
| `main.c` | Banner, cache-maintenance and timer self-tests, echo loop. |
| `test/host_test.c` | `make pump-test`. |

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
| 0x00100000-0x03FFFFFF | DDR, free (future GEM descriptor rings, buffers). |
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
DMA coherency is by explicit `dcache_*_range` calls; keep DMA buffers 32-byte aligned.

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

On the UART (measured on the board 2026-12-10; the build id and date vary):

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

`serialsh.py watch` only listens; to try the echo, use an interactive terminal such as
`screen /dev/ttyUSB1 115200` (exit: Ctrl-a k y). `screen` does no local echo, so the
characters that appear are pump's echo; the `rx` count in the heartbeat counts what pump
received. The heartbeat's ISR is UART0's raw interrupt status: 0x20 RX overflow, 0x40
framing error, 0x80 parity error would show receive problems.

## From SD (Phase 0 §4)

`make sdimage` builds `build/sdimage/sd.img` and the loose `boot.bin` + `u-boot.img`:
`u-boot.img` is a FIT with pump.bin as the U-Boot firmware (load = entry = 0x04000000) and the
PL bitstream as an `fpga` loadable, so the SPL configures the PL and jumps to pump with no
U-Boot proper. Card writing, expected output and the U-Boot-proper fallback:
[boot/README.md](../../boot/README.md). Not yet run on the board.
