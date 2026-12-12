#!/usr/bin/env bash
# Area of hdmi_capture_top (or another rtl/hdmi top) per module: yosys synth_xilinx -abc9
# twice, (a) flat (as rtl/hdmi/build.sh) for the total, (b) flattened except for the
# modules in KEEP (keep_hierarchy; their own submodules are flattened into them, so unused
# outputs inside them are pruned as in the flat run); cap_area.py turns (b) into
# per-instance totals. A kept boundary still stops constants and unused-output pruning
# across it, so (b) sums a little above (a).
#   rtl/hdmi/tools/area/cap_area.sh [top] [srcdir]
#   srcdir (default .): a tree with rtl/hdmi, rtl/ps7 (a scratch copy for prototypes)
#   OUT=<dir> (default build/cap_area/<top>), FLAT=0 / HIER=0 to skip one run,
#   KEEP="mod ..." module name patterns kept as hierarchy (default below; KEEP=* = all).
#   EXTRA="file.v ..." more sources (e.g. rtl/hdmi/tools/area/cap_modea_top.v, the mode A
#   capture design: DEBUG=0, MSYS_CORE=1, video-tap sink).
# Needs `source pynq/env.sh`. Runs at nice 19 and waits for 1.5 GB MemAvailable.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
R=$PWD
TOP=${1:-hdmi_capture_top}
S=$(readlink -f "${2:-.}")
B=${OUT:-build/cap_area/$TOP}
mkdir -p "$B" build/cap_area/tmp
B=$(readlink -f "$B")
export TMPDIR=$R/build/cap_area/tmp
SRC=""
for f in "$S"/rtl/hdmi/*.v "$S"/rtl/hdmi/xil/*.v "$S"/rtl/ps7/*.v "$S"/rtl/hdmi/top/*.v; do SRC="$SRC $f"; done
for f in ${EXTRA:-}; do SRC="$SRC $(readlink -f "$f")"; done
cp "$S"/rtl/hdmi/*.hex "$B/"
wait_mem() {
	local av
	while av=$(free -m | awk '/Mem:/{print $7}'); ((av < 1500)); do
		echo "waiting: MemAvailable $av MB" >&2; sleep 30
	done
}
if [[ ${FLAT:-1} == 1 ]]; then
	wait_mem
	(cd "$B" && nice -n 19 yosys -q -l flat.log -p "read_verilog -sv -I$S/rtl/hdmi $SRC; \
		synth_xilinx -flatten -abc9 -arch xc7 -top $TOP; tee -q -o flat.stat stat; write_json flat.json")
fi
KEEP=${KEEP:-"hdmi_rx_board hdmi_rx_core rx_lane_align rx_decode rx_deskew rx_mode_detect hdmi_audio
	hdmi_island_dec hdmi_pkt_parse hdmi_pkt_ecc aud_jtag aud_fifo aud_cdc pts90k pts_sync cdc_hold
	ps7_capture cap_audio gp0_split ps7_regs edid_proxy edid_i2c xil_bscan rx_clock_ctrl frame_crc
	hdmi_repeater"}
SETK=""
for k in $KEEP; do SETK="$SETK setattr -mod -set keep_hierarchy 1 $k *\\\\$k *\\\\$k\\\\*;"; done
if [[ ${HIER:-1} == 1 ]]; then
	wait_mem
	(cd "$B" && nice -n 19 yosys -q -l hier.log -p "read_verilog -sv -I$S/rtl/hdmi $SRC; \
		hierarchy -top $TOP; $SETK synth_xilinx -flatten -abc9 -arch xc7 -top $TOP; \
		tee -q -o hier.stat stat; tee -q -o hier.stat.json stat -json")
	python3 "$R/rtl/hdmi/tools/area/cap_area.py" "$B/hier.stat.json" "$TOP" >"$B/breakdown.txt"
	cat "$B/breakdown.txt"
fi
# PACK=1: nextpnr --pack-only on flat.json (fork binary, one nextpnr at a time) and
# rtl/h264/eval/lut_sites.py on the packed netlist -> pack.log, lut_sites.txt
if [[ ${PACK:-0} == 1 ]]; then
	while pgrep -f '[n]extpnr-himbaechel --json' >/dev/null; do echo "waiting: another nextpnr runs" >&2; sleep 30; done
	wait_mem
	nice -n 19 nextpnr-xilinx --chipdb "$R/build/chipdb/chipdb-xc7z020clg400-1.bin" \
		--xdc "$R/constraints/pynq_z1_hdmi.xdc" --json "$B/flat.json" --pack-only \
		--write "$B/packed.json" >"$B/pack.log" 2>&1 || { tail -20 "$B/pack.log"; exit 1; }
	wait_mem
	nice -n 19 python3 "$R/rtl/h264/eval/lut_sites.py" "$B/packed.json" >"$B/lut_sites.txt"
	rm -f "$B/packed.json"
	grep -E "LUT positions|^Info:\s+(SLICE_LUTX|SLICE_FFX|CARRY4):" "$B/pack.log"
	grep -iE "sites|bound" "$B/lut_sites.txt"
fi
