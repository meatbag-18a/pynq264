# fpga-video-mirror top-level targets (source pynq/env.sh first).
#
#   make sim        all cocotb benches (sim/hdmi/run.py)
#   make bits       every HDMI/PS7 bitstream -> build/hdmi/<top>/<top>.bit
#   make <top>      one of them, e.g. make hdmi_passthrough_top
#   make memtest    bare-metal DDR test for CPU0 (jtag/bringup.sh ddr)
#   make uboot      U-Boot SPL + proper from pynq/src/u-boot (jtag/bringup.sh spl)
#   make ps7tcl     build/jtag/ps7_init.tcl from the vendored ps7_init
# hdmi_rx_top (Phase 2 DVI re-encode) misses timing since the DRP change and is not in `bits`
# (docs/phases/02-results.md); build it by name.
TOPS = hdmi_tx_top hdmi_tx_720p_top \
       hdmi_passthrough_top ps7_gate_top spike_top

.PHONY: sim bits $(TOPS) hdmi_rx_top memtest uboot ps7tcl
sim:
	sim/hdmi/run.py
bits: $(TOPS)
$(TOPS) hdmi_rx_top:
	rtl/hdmi/build.sh $@
uboot:
	tools/build-uboot.sh
ps7tcl:
	python3 tools/ps7_init_tcl.py

# Bare-metal DDR test, loaded into OCM over JTAG. DDR starts at address 0: without
# -fno-delete-null-pointer-checks GCC turns accesses to it into a trap. (From audio-mechanic.)
MT_CC = arm-none-eabi-gcc
MT_CFLAGS = -mcpu=cortex-a9 -marm -O2 -ffreestanding -fno-delete-null-pointer-checks -fno-builtin \
            -fno-tree-loop-distribute-patterns -nostdlib -Wall -Wextra
memtest: build/memtest/memtest.bin
build/memtest/memtest.bin: sw/memtest/start.S sw/memtest/memtest.c sw/memtest/memtest.ld
	@mkdir -p $(@D)
	$(MT_CC) $(MT_CFLAGS) -T sw/memtest/memtest.ld -o build/memtest/memtest.elf sw/memtest/start.S sw/memtest/memtest.c
	arm-none-eabi-objcopy -O binary build/memtest/memtest.elf $@
	@ls -l $@
