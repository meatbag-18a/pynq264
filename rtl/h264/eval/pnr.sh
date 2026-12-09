#!/usr/bin/env bash
# Phase 6: synthesise + place and route h264_intra_core for the XC7Z020-1
# (PYNQ-Z1) with yosys + nextpnr-xilinx, to report resources and Fmax.
# Needs `source pynq/env.sh` and the RTLIL from rtl/h264/import_hardh264.sh
# (or sim/hardh264/build.sh). Generates the chip database on first use.
set -euo pipefail
cd "$(dirname "$0")/../../.."
B=build/h264/pnr
DB=build/chipdb/chipdb-xc7z020clg400-1.bin
mkdir -p "$B" build/chipdb
if [[ ! -f $DB ]]; then
	python3 "$NEXTPNR_XILINX_DIR/share/nextpnr/himbaechel/uarch/xilinx/gen/xilinx_gen.py" \
		--xray "$PRJXRAY_DB_DIR/zynq7" --device xc7z020 --bba build/chipdb/xc7z020.bba
	bbasm -l build/chipdb/xc7z020.bba "$DB"
	rm -f build/chipdb/xc7z020.bba
fi
yosys -q -l "$B/synth.log" -s rtl/h264/hardh264.ys -p "read_verilog rtl/h264/eval/h264_timing_top.v; \
	hierarchy -top h264_timing_top; delete t:\$assert; \
	synth_xilinx -flatten -abc9 -arch xc7 -top h264_timing_top; check; stat; write_json $B/top.json"
nextpnr-xilinx --chipdb "$DB" --xdc rtl/h264/eval/pynq_z1_timing.xdc --json "$B/top.json" \
	--fasm "$B/top.fasm" --freq "${FREQ:-125}" --seed "${SEED:-1}" >"$B/pnr.log" 2>&1 || true
grep -E "Max frequency" "$B/pnr.log" | tail -1
grep -A40 "Device utilisation" "$B/pnr.log" | grep -vE ":\s+0/" | sed -n 2,12p
