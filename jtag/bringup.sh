#!/usr/bin/env bash
# JTAG-only bring-up of the PYNQ-Z1: no SD card, no Linux. Board in JTAG boot mode (JP4).
# Adapted from audio-mechanic/pynq/jtag/bringup.sh (90e130a), proven on this board there.
#
#   jtag/bringup.sh scan            list the JTAG chain (expect the xc7z020 PL TAP + ARM DAP)
#   jtag/bringup.sh load BIT        configure the PL only (PL-only designs: the HDMI phases)
#   jtag/bringup.sh gate            ps7_init over JTAG, load build/ps7/ps7_gate_top.bit,
#                                   post-config, then the PS/PL register checks (Gate A)
#   jtag/bringup.sh ddr [PASSES]    ps7_init with DDR, then sw/memtest on CPU0 over all 512 MB
#                                   (make memtest first; ~6 min per pass)
#   jtag/bringup.sh spl             U-Boot SPL from OCM, then U-Boot proper from DDR; the console
#                                   is /dev/ttyUSB1 (make uboot first; tools/serialsh.py watch)
#   jtag/bringup.sh pump            ps7_init with DDR, then sw/pump (make pump) from DDR at
#                                   0x04000000 on CPU0; it prints on /dev/ttyUSB1
#   jtag/bringup.sh pump spl        the same through U-Boot SPL (SPL runs ps7_init, parks at
#                                   0x04000000; pump.bin replaces U-Boot proper there)
#   jtag/bringup.sh hp0 [BIT]       ps7_init with DDR, load build/hdmi/ps7_hp0_probe_top (Phase 5
#                                   S_AXI_HP0 probe), post_config, then jtag/hp0.tcl: pattern
#                                   writes to DDR read back over the AHB-AP, and the capture
#                                   engine with a synthetic audio source; prints HP0 PROBE PASS/FAIL
#   jtag/bringup.sh capture [SECS] [OUT] [BIT]
#                                   ps7_init with DDR, load build/hdmi/hdmi_capture_top (Phase 5),
#                                   post_config, wait for HDMI audio, capture SECS (<= 2, default 2)
#                                   seconds into DDR, read index + ring over the AHB-AP, then
#                                   jtag/capture_wav.py: checks and OUT.wav (default build/jtag/cap)
#   jtag/bringup.sh hdmist [clear]  bring-up status words of a running mode A design (lock, mode,
#                                   error flags: capture engine 0x58-0x64) over the AHB-AP; loads
#                                   nothing and leaves the CPU running; `clear` resets err_sticky
#
# openFPGALoader and OpenOCD share FTDI channel A, so they run one after the other. CPU0 is
# left halted between steps (the PS keeps its clocks and the PL its configuration).
# Filter this output with `grep -a`: openFPGALoader prints NUL bytes.
set -euo pipefail
cd "$(dirname "$0")/.."
J=build/jtag
mkdir -p "$J"
[[ -f $J/ps7_init.tcl ]] || python3 tools/ps7_init_tcl.py >/dev/null
SUDO=${SUDO-sudo}
OCD=($SUDO openocd -f jtag/pynq-z1.cfg -f "$J/ps7_init.tcl" -f jtag/regs.tcl)
OFL=($SUDO openFPGALoader -c digilent)
U=build/uboot/src

case "${1:-}" in
scan)
	"${OFL[@]}" --detect
	"${OCD[@]}" -c "init; scan_chain; shutdown"
	;;
load)
	[[ -f ${2:-} ]] || { echo "usage: $0 load FILE.bit" >&2; exit 1; }
	"${OFL[@]}" "$2"
	;;
gate)
	bit=${2:-build/hdmi/ps7_gate_top/ps7_gate_top.bit}
	[[ -f $bit ]] || { echo "missing $bit: rtl/hdmi/build.sh ps7_gate_top" >&2; exit 1; }
	# pre_config first: the PL is held in reset and fenced off from the PS while the PLLs
	# re-lock and openFPGALoader reconfigures it; post_config (next session) undoes it.
	"${OCD[@]}" -c "init; targets zynq.cpu0; halt; ps7_pre_config; ps7_init 1; shutdown"
	"${OFL[@]}" "$bit"
	"${OCD[@]}" -c "init; targets zynq.cpu0; halt; ps7_post_config; gate_check; shutdown"
	;;
ddr)
	[[ -f build/memtest/memtest.bin ]] || make memtest >/dev/null
	"${OCD[@]}" -f jtag/ddr.tcl -c "init; ddr_init; ddr_memtest $PWD/build/memtest/memtest.bin ${2:-1}; shutdown" 2>&1 |
		grep -a --line-buffered -vE '^(Info|Licensed|For bug|\s+http|Open On)'
	;;
spl)
	[[ -f $U/spl/u-boot-spl.bin && -f $U/u-boot-dtb.bin ]] || make uboot
	# The SPL runs ps7_init (MIO, PLLs, DDR), prints its banner, finds no payload in RAM and
	# parks; then U-Boot proper is loaded into DDR and started. Never use U-Boot's `reset` on
	# JTAG: it is the SLCR soft reset that takes down CPU debug until a power cycle.
	"${OCD[@]}" -f jtag/spl.tcl -c "init; spl_run $PWD/$U/spl/u-boot-spl.bin; sleep 3000; \
		spl_uboot $PWD/$U/u-boot-dtb.bin; shutdown" 2>&1 | grep -a --line-buffered -E 'SPL|U-Boot|stopped|Error'
	;;
pump)
	make -s pump >/dev/null
	P=$PWD/build/pump/pump.bin
	if [[ ${2:-} == spl ]]; then
		[[ -f $U/spl/u-boot-spl.bin ]] || make uboot
		"${OCD[@]}" -f jtag/spl.tcl -c "init; spl_run $PWD/$U/spl/u-boot-spl.bin; sleep 3000; \
			spl_uboot $P 0x04000000; shutdown" 2>&1 | grep -a --line-buffered -E 'SPL|started|stopped|Error'
	else
		"${OCD[@]}" -f jtag/ddr.tcl -f jtag/spl.tcl -f jtag/pump.tcl -c "init; pump_run $P; shutdown" 2>&1 |
			grep -a --line-buffered -E 'DDRC|pump|Error'
	fi
	;;
hp0)
	bit=${2:-build/hdmi/ps7_hp0_probe_top/ps7_hp0_probe_top.bit}
	[[ -f $bit ]] || { echo "missing $bit: rtl/hdmi/build.sh ps7_hp0_probe_top" >&2; exit 1; }
	# as `gate` (pre_config before the PL is reloaded: safe on a live board), but ps7_init WITH DDR (the probe writes to DDR at 0x0A000000-0x0A2FFFFF);
	# CPU1 parked first (it may run stale code from DDR), CPU0 stays halted throughout
	"${OCD[@]}" -f jtag/spl.tcl -c "init; cpu1_park; targets zynq.cpu0; halt; ps7_pre_config; ps7_init 0; \
		echo [format {DDRC operating_mode %d (1 = normal)} [expr {[ps7_rd 0xF8006054] & 7}]]; shutdown"
	"${OFL[@]}" "$bit"
	"${OCD[@]}" -f jtag/hp0.tcl -c "init; targets zynq.cpu0; halt; ps7_post_config; hp0_run; shutdown" 2>&1 |
		grep -a --line-buffered -vE '^(Info|Licensed|For bug|\s+http|Open On)'
	echo "NOTE: a PS7 design is loaded and the PS is live. To go back to a PL-only bitstream, run"
	echo "      ps7_pre_config first (or power-cycle); a plain 'jtag/bringup.sh load' now wedges CPU"
	echo "      debug until a power cycle (docs/board/pynq-z1.md)."
	;;
hdmist)
	# no halt, no init: the AHB-AP reads GP0 beside the running CPU (pl_check refuses a dead PL)
	"${OCD[@]}" -c "init; hdmi_st [expr {\"${2:-}\" eq \"clear\"}]; shutdown" 2>&1 |
		grep -a -vE '^(Info|Licensed|For bug|\s+http|Open On)'
	;;
capture)
	# pre_config (PL fenced and held in reset) before the bitstream load, as `gate`/`hp0`
	secs=${2:-2}; out=${3:-$J/cap}
	bit=${4:-build/hdmi/hdmi_capture_top/hdmi_capture_top.bit}
	[[ -f $bit ]] || { echo "missing $bit: rtl/hdmi/build.sh hdmi_capture_top" >&2; exit 1; }
	"${OCD[@]}" -f jtag/spl.tcl -c "init; cpu1_park; targets zynq.cpu0; halt; ps7_pre_config; ps7_init 0; \
		echo [format {DDRC operating_mode %d (1 = normal)} [expr {[ps7_rd 0xF8006054] & 7}]]; shutdown"
	"${OFL[@]}" "$bit"
	"${OCD[@]}" -f jtag/capture.tcl -c "init; targets zynq.cpu0; halt; ps7_post_config; cap_run $secs; shutdown" \
		>"$out.log" 2>&1 || true
	grep -a -vE '^(Info|Licensed|For bug|\s+http|Open On|IDX|RING)' "$out.log"
	python3 jtag/capture_wav.py "$out.log" "$out.wav" || true
	echo "NOTE: a PS7 design is loaded and the PS is live. To go back to a PL-only bitstream, run"
	echo "      ps7_pre_config first (or power-cycle); a plain 'jtag/bringup.sh load' now wedges CPU"
	echo "      debug until a power cycle (docs/board/pynq-z1.md)."
	;;
*)
	sed -n '2,28p' "$0"; exit 1 ;;
esac
