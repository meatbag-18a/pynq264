# boot/: SD card boot (Phase 0 §4)

BootROM → U-Boot SPL (with the vendored ps7_init) → PL configured → `sw/pump`, with **no
U-Boot proper** (PLAN.md §6).

| File | What |
|---|---|
| `dts/zynq-pynq-z1.dts` | Board device tree (SPL and U-Boot proper; SD card detect on MIO 47) |
| `uboot.fragment` | Config on top of `xilinx_zynq_virt_defconfig` (`tools/build-uboot.sh`) |
| `pump-fpga.its` | FIT source for `u-boot.img`: pump.bin as firmware + bitstream as an `fpga` loadable |
| `pump.its` | The same without a bitstream (`make sdimage BIT=`) |

## Build

```bash
source pynq/env.sh
make sdimage                       # BIT defaults to build/hdmi/ps7_gate_top/ps7_gate_top.bit
make sdimage BIT=path/to/mirror.bit
make sdimage BIT=                  # no bitstream: the PL stays unconfigured
```

`make sdimage` runs `make uboot pump` (not the bitstream build; run `make ps7_gate_top`
first if the stand-in is missing) and then `tools/build-sdimage.sh`, which needs no root,
mounts or loop devices (sfdisk, mkfs.fat and mtools work on plain files; Debian packages pinned
in `pynq/debs.txt`). Output:

| Path | What |
|---|---|
| `build/sdimage/sd.img` | 65 MiB: MBR, partition 1 = 64 MiB FAT32 (type 0x0c, bootable, label `BOOT`) at 1 MiB, holding the two files below |
| `build/sdimage/boot/boot.bin` | U-Boot SPL (`spl/boot.bin`) with the Zynq boot header; the BootROM copies it to OCM at 0 and runs it |
| `build/sdimage/boot/u-boot.img` | FIT (external data, `mkimage -E`): `pump` (type firmware, os u-boot, load = entry = 0x04000000) and `fpga` (type fpga, load 0x10000000, `compatible = "u-boot,fpga-legacy"`) |

The script prints the boot header check, `dumpimage -l` of the FIT and `mdir` of the image.

## How the SPL boots it (U-Boot v2026.10, read from `pynq/src/u-boot`)

- **BootROM** (JP4 on SD): reads `BOOT.BIN` from the first FAT partition, checks the header
  (width word 0xAA995566, `XNLX`, checksum over 0x20-0x44) and copies the image (offset 0x8c0)
  to OCM. U-Boot's mkimage records the output file size (header included) as the image
  length, 0x8c0 more than the SPL data (`tools/zynqimage.c`); this is upstream behaviour and
  booted on this board in audio-mechanic. The limit that matters is 192 KB (OCM); the SPL is
  126 KB (`CONFIG_SPL_MAX_SIZE` 0x30000).
- **SPL** (`arch/arm/mach-zynq/spl.c`): `ps7_init()` (MIO, PLLs, DDR), console on UART0;
  `spl_soc_init()` → `arch_early_init_r()` registers the xc7z020 with the FPGA framework
  (`CONFIG_SPL_FPGA`, `CONFIG_ARCH_EARLY_INIT_R`). Boot mode SD → `BOOT_DEVICE_MMC1`;
  `spl_mmc_boot_mode()` returns FS mode (`CONFIG_SPL_FS_FAT`), so it loads
  `CONFIG_SPL_FS_LOAD_PAYLOAD_NAME` = **`u-boot.img`** from partition
  `CONFIG_SYS_MMCSD_FS_BOOT_PARTITION` = 1.
- **FIT** (`common/spl/spl_fit.c`): the configuration whose description matches the board
  (`zynq-pynq-z1`, else `default`); FIT signatures/hashes are **not** checked in the SPL
  (`CONFIG_SPL_FIT_SIGNATURE` is off; the crc32 nodes are for `dumpimage`/U-Boot proper).
  `firmware` is loaded to its `load` address. Because its os is `u-boot`, the SPL copies its
  own DTB right after it (0x04000000 + size, inside pump's BSS, which pump clears; harmless).
  Each `loadables` entry is then loaded to its `load` address (required: an `fpga` image
  without one fails with "No load address and no buffer"); an image of type `fpga` goes
  through `fpga_load()` → `zynq_load()` (`drivers/fpga/zynqpl.c`, PCAP DMA), which prints
  `FPGA image loaded from FIT`. (The older `fpga = ...` property in the configuration also
  works but prints a deprecation warning.)
- **Bitstream format**: `zynq_load()` needs the data to start exactly at the configuration
  words (8 × 0xFFFFFFFF, 0x000000BB, 0x11220044, 2 × 0xFFFFFFFF, 0xAA995566); a `.bit`
  header in front fails with "Bitstream is not validated yet". It accepts either byte order
  and must sit above 1 MB. `tools/bit2bin.py` strips the header and byte-swaps the 32-bit
  words (as bootgen's `.bin`), so the aligned buffer goes to the DMA unchanged.
- **Jump**: `spl_board_prepare_for_boot()` → `ps7_post_config()` (PS-PL level shifters on),
  then a plain branch to the entry point 0x04000000 in SVC mode. The SPL runs with the D-cache
  off (`CONFIG_SPL_SYS_DCACHE_OFF`), so the image is in DDR with no dirty lines, which is
  pump's entry contract (`sw/pump/README.md`). CPU1 is still in the BootROM's wait loop.

Memory during the boot: SPL in OCM at 0, SPL BSS 0x100000, SPL malloc 0x200000-0x2200000
(FIT header), pump 0x04000000-0x04019800, bitstream staging 0x10000000 (~3.9 MB, free once
pump runs).

## Writing a card (destructive, done by the user)

`dd` overwrites the whole target device. Check the device name first: plug the card in and
compare `lsblk` before and after; the card is the new disk of about its size, e.g. `sdX` or
`mmcblk0` (never the disk your system runs from).

```bash
lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS
sudo umount /dev/sdX?* 2>/dev/null          # if the desktop auto-mounted a partition
sudo dd if=build/sdimage/sd.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

(For an `mmcblk0` reader: `of=/dev/mmcblk0`, and unmount `/dev/mmcblk0p*`.) In a Qubes
AppVM, attach the card reader to the qube first; the device name is the one inside the qube.

**Alternative, keeping an existing FAT card**: copy `build/sdimage/boot/boot.bin` and
`build/sdimage/boot/u-boot.img` to the root of its first partition (FAT16/FAT32, MBR) and
remove any other `u-boot.img`/`boot.bin`. Other files there are ignored.

## Boot test

1. Power off. **JP4 → SD**. Card in the slot. Micro-USB on PROG/UART (power via USB, JP5).
2. On the PC: `python3 tools/serialsh.py watch 60` (UART0 on /dev/ttyUSB1, 115200 8N1).
3. Power on (or press SRST, the PS reset; PROG only clears the PL). Expected within a few
   seconds:

```
U-Boot SPL 2026.10 (...)
...
Trying to boot from MMC1
FPGA image loaded from FIT          (not with BIT=)
hello
pump <git describe> (built <UTC date>)
  CPU 650 MHz (ARM PLL 1300, DDR PLL 1050, IO PLL 1000 MHz), CPU_3x2x 325 MHz
  ...
  cache maintenance self-test: PASS (0 words wrong)
  1000 ms by the global timer = 1000 private-timer ticks (1000 Hz): PASS
ready: characters typed here are echoed; uptime every 10 s
```

With the ps7_gate_top stand-in, **LD3** blinks (bitstream loaded, 125 MHz PL clock) and
**LD2** blinks (FCLK0 from ps7_init). The green DONE LED lights once the PL is configured.

If it stops after the SPL banner: `spl_load_image_fat: error reading image u-boot.img` means
the file isn't on partition 1 or the card isn't detected (MIO 47); `Cannot load the image to
the FPGA` means the bitstream was rejected (check it with `tools/bit2bin.py`); nothing after
`FPGA image loaded from FIT` means pump didn't start (try `make sdimage BIT=` to rule the PL
out, and `jtag/bringup.sh pump spl` for the JTAG route).

## Fallback: U-Boot proper (debug only, not built by `make sdimage`)

To get a `Zynq>` prompt from the card instead: put U-Boot's own FIT
(`build/uboot/src/u-boot.img`) as `u-boot.img`, plus `mirror.bit` (a plain `.bit`: PREBOOT in
`uboot.fragment` loads it with `fpga loadb`) and `build/pump/pump.bin`, next to `boot.bin`.
Then, at the prompt:

```
fatload mmc 0:1 0x04000000 pump.bin; dcache flush; dcache off; go 0x04000000
```
