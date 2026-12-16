# fpga-video-mirror top-level targets (source pynq/env.sh first).
#
#   make sim        all cocotb benches (sim/hdmi/run.py)
#   make bits       every HDMI/PS7 bitstream -> build/hdmi/<top>/<top>.bit
#   make <top>      one of them, e.g. make hdmi_passthrough_top
#   make memtest    bare-metal DDR test for CPU0 (jtag/bringup.sh ddr)
#   make pump       bare-metal application sw/pump -> build/pump/pump.{elf,bin} (jtag/bringup.sh pump)
#   make pump-test  host-side tests of sw/pump: printf, clocks, network logic, TS/302M mux (vs a
#                   Python model and ffmpeg), rtx window/NACKs, UDP loopback with injected loss
#   make uboot      U-Boot SPL + proper from pynq/src/u-boot (jtag/bringup.sh spl)
#   make sdimage    SD boot (SPL-only, boot/README.md): build/sdimage/sd.img (MBR + 64 MiB FAT32)
#                   and build/sdimage/boot/{boot.bin,u-boot.img}; u-boot.img is a FIT of pump.bin
#                   + the PL bitstream BIT (default: the ps7_gate_top stand-in; BIT= for none).
#                   Builds uboot and pump, not the bitstream. Writing a card: boot/README.md.
#   make ps7tcl     build/jtag/ps7_init.tcl from the vendored ps7_init
# hdmi_rx_top (Phase 2 DVI re-encode) misses timing since the DRP change and is not in `bits`
# (docs/phases/02-results.md); build it by name.
TOPS = hdmi_tx_top hdmi_tx_720p_top \
       hdmi_passthrough_top ps7_gate_top spike_top

.PHONY: sim bits $(TOPS) hdmi_rx_top memtest pump pump-test uboot sdimage ps7tcl FORCE
sim:
	sim/hdmi/run.py
bits: $(TOPS)
$(TOPS) hdmi_rx_top:
	rtl/hdmi/build.sh $@
uboot:
	tools/build-uboot.sh
ps7tcl:
	python3 tools/ps7_init_tcl.py

# Stand-in until the real mirror.bit exists (PL designs for the SD path must instantiate PS7).
BIT ?= build/hdmi/ps7_gate_top/ps7_gate_top.bit
sdimage: uboot pump
	tools/build-sdimage.sh $(BIT)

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

# Bare-metal application (sw/pump), linked for DDR at 0x04000000 (sw/pump/README.md). Same
# flags as memtest plus NEON/VFP (enabled in start.S before any C) and libgcc for division.
# The build id (git describe) is baked into the banner; id.txt changes only when it does.
PUMP_CFLAGS = $(MT_CFLAGS) -mfpu=neon -mfloat-abi=hard -g
PUMP_SRC = $(wildcard sw/pump/*.S sw/pump/*.c)
PUMP_ID := $(shell git describe --always --dirty --abbrev=12 2>/dev/null || echo unknown)
pump: build/pump/pump.bin
build/pump/id.txt: FORCE
	@mkdir -p $(@D)
	@echo '$(PUMP_ID)' | cmp -s - $@ || echo '$(PUMP_ID)' > $@
build/pump/pump.elf: $(PUMP_SRC) $(wildcard sw/pump/*.h) sw/pump/pump.ld build/pump/id.txt
	$(MT_CC) $(PUMP_CFLAGS) -DBUILD_ID='"$(PUMP_ID)"' -DBUILD_DATE='"'"$$(date -u +%Y-%m-%dT%H:%MZ)"'"' \
		-T sw/pump/pump.ld -Wl,-Map=build/pump/pump.map -Wl,--build-id=none -o $@ $(PUMP_SRC) -lgcc
build/pump/pump.bin: build/pump/pump.elf
	arm-none-eabi-objcopy -O binary $< $@
	@arm-none-eabi-size $<
	@ls -l $@
PUMP_PURE = sw/pump/fmt.c sw/pump/clk.c sw/pump/util.c sw/pump/inet.c sw/pump/mii.c sw/pump/ctrl.c \
	sw/pump/ts.c sw/pump/s302m.c sw/pump/mux.c sw/pump/rtx.c sw/pump/tss.c sw/pump/synth.c \
	sw/pump/capture.c sw/pump/h264hdr.c sw/pump/rc.c sw/pump/venc.c
PUMP_VES = sw/pump/test/data/core_320x192_q32.264
PUMP_VMD5 = sw/pump/test/data/core_320x192_q32.md5
PUMP_RCSIM = --trace sw/pump/test/data/rc_trace_1080p.txt \
	--scenario crowd_run:10,static:5,old_town:10,minecraft:10,graphics:5,crowd_run:5
PUMP_HOST_CC = cc -std=c11 -O2 -Wall -Wextra -Werror -DPUMP_HOST -Isw/pump -Ibuild/pump
# Unit tests, then the host build of the stream side (pumphost): TS files checked by
# check_ts.py (and ffmpeg if installed), and the UDP loopback test of both formats with
# injected loss (test/loopback.sh).
pump-test:
	@mkdir -p build/pump
	python3 sw/pump/test/gen_vectors.py build/pump/vectors.h
	python3 sw/pump/test/ts_model.py --ffmpeg-check build/pump/ts_vectors.h
	$(PUMP_HOST_CC) -o build/pump/host_test sw/pump/test/host_test.c sw/pump/test/net_test.c \
		sw/pump/test/ts_test.c sw/pump/test/video_test.c $(PUMP_PURE) -lm
	build/pump/host_test
	$(PUMP_HOST_CC) -o build/pump/pumphost sw/pump/test/pumphost.c $(PUMP_PURE)
	build/pump/pumphost file build/pump/t48.ts --seconds 10 --fs 48000
	python3 sw/pump/test/check_ts.py build/pump/t48.ts --rate 4000000 --min-seconds 9.9 --ffmpeg
	build/pump/pumphost file build/pump/t44.ts --seconds 5 --fs 44100 --rate 20000000 \
		--start90 8589800000
	python3 sw/pump/test/check_ts.py build/pump/t44.ts --rate 20000000 --min-seconds 4.9 --ffmpeg
	build/pump/pumphost file build/pump/t32.ts --seconds 5 --fs 32000 --rate 3500000 --delay 40
	python3 sw/pump/test/check_ts.py build/pump/t32.ts --rate 3500000 --min-seconds 4.9 --ffmpeg
	build/pump/pumphost file build/pump/va.ts --seconds 5 --video $(PUMP_VES) --width 320 \
		--height 180 --bitrate 2000000
	python3 sw/pump/test/check_ts.py build/pump/va.ts --rate 5535478 --min-seconds 4.9 --ffmpeg \
		--video --video-md5 $(PUMP_VMD5) --min-video-frames 145
	build/pump/pumphost file build/pump/vb.ts --seconds 5 --video $(PUMP_VES) --width 320 \
		--height 180 --bitrate 2000000 --rc vbr --range limited --start90 8589800000
	python3 sw/pump/test/check_ts.py build/pump/vb.ts --min-seconds 4.9 --ffmpeg --video \
		--video-md5 $(PUMP_VMD5) --min-video-frames 145
	# mode A without source audio (HDMI sends none): the mux's silence; real audio stopping
	# and starting mid-stream; broken variants: without the silence, and a wrong window
	build/pump/pumphost file build/pump/sa.ts --seconds 5 --video $(PUMP_VES) --width 320 \
		--height 180 --bitrate 2000000 --mute 1-2
	python3 sw/pump/test/check_ts.py build/pump/sa.ts --rate 5535478 --min-seconds 4.9 --ffmpeg \
		--video --video-md5 $(PUMP_VMD5) --min-video-frames 145 --mute 1-2 --strict-end
	build/pump/pumphost file build/pump/sb.ts --seconds 5 --video $(PUMP_VES) --width 320 \
		--height 180 --bitrate 2000000 --fs 44100 --mute 0-1.5,3-99 --start90 8589800000
	python3 sw/pump/test/check_ts.py build/pump/sb.ts --min-seconds 4.85 --ffmpeg --video \
		--video-md5 $(PUMP_VMD5) --min-video-frames 145 --mute 0-1.5,3-99
	build/pump/pumphost file build/pump/sc.ts --seconds 5 --video $(PUMP_VES) --width 320 \
		--height 180 --bitrate 2000000 --mute 0-99
	python3 sw/pump/test/check_ts.py build/pump/sc.ts --rate 5535478 --min-seconds 4.85 --ffmpeg \
		--video --min-video-frames 145 --mute 0-99
	build/pump/pumphost file build/pump/sd.ts --seconds 5 --fs 32000 --rate 3500000 --delay 40 \
		--mute 1-2 --silence on
	python3 sw/pump/test/check_ts.py build/pump/sd.ts --rate 3500000 --min-seconds 4.9 --ffmpeg \
		--mute 1-2
	build/pump/pumphost file build/pump/sx.ts --seconds 5 --video $(PUMP_VES) --width 320 \
		--height 180 --bitrate 2000000 --mute 0-99 --silence off
	! python3 sw/pump/test/check_ts.py build/pump/sx.ts --min-seconds 4.85 --ffmpeg --video \
		--mute 0-99 > build/pump/sx.check.txt 2>&1
	grep -q 'only 0.000 s of audio' build/pump/sx.check.txt
	! python3 sw/pump/test/check_ts.py build/pump/sa.ts --min-seconds 4.9 --video --mute 1-1.5 \
		> build/pump/sw.check.txt 2>&1
	grep -q 'outside the mute windows' build/pump/sw.check.txt
	@echo "silence: broken variants (no silence; wrong window) detected"
	build/pump/pumphost file - --seconds 45 $(PUMP_RCSIM) --bitrate 240000000 --check-cbr 3 --check-qp-jumps 4
	build/pump/pumphost file - --seconds 45 $(PUMP_RCSIM) --bitrate 50000000 --check-cbr 3 --check-qp-jumps 4
	build/pump/pumphost file - --seconds 45 $(PUMP_RCSIM) --bitrate 20000000 --check-cbr 3 --check-qp-jumps 4
	build/pump/pumphost file - --seconds 45 $(PUMP_RCSIM) --bitrate 50000000 --idr 1 --check-cbr 3 --check-qp-jumps 4
	build/pump/pumphost file - --seconds 45 $(PUMP_RCSIM) --bitrate 50000000 --idr 30 --check-cbr 3 --check-qp-jumps 4
	build/pump/pumphost file - --seconds 45 $(PUMP_RCSIM) --bitrate 50000000 --rc vbr --check-cbr 6 --check-qp-jumps 4
	sw/pump/test/rc_matrix.sh build/pump/pumphost
	sw/pump/test/loopback.sh build/pump
FORCE:
