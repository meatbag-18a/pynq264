#!/usr/bin/env bash
# Synthesise, place and route an HDMI design for the PYNQ-Z1 (XC7Z020-1)
# with the open flow: yosys -> nextpnr-xilinx -> fasm2frames -> xc7frames2bit.
# Usage: rtl/hdmi/build.sh <top> [extra .v files...]
#   Needs `source pynq/env.sh` and build/chipdb/chipdb-xc7z020clg400-1.bin
#   (rtl/h264/eval/pnr.sh generates it). Outputs in build/hdmi/<top>/.
#   SEED=n picks the placer seed.
set -euo pipefail
cd "$(dirname "$0")/../.."
TOP=$1; shift
B=build/hdmi/$TOP
DB=build/chipdb/chipdb-xc7z020clg400-1.bin
PART=xc7z020clg400-1
mkdir -p "$B"
SRC=$(ls rtl/hdmi/*.v rtl/hdmi/xil/*.v 2>/dev/null | tr "\n" " " || true)
TOPSRC=$(ls rtl/hdmi/top/*.v rtl/hdmi/spike/"$TOP".v 2>/dev/null | tr "\n" " " || true)
cp rtl/hdmi/*.hex "$B/" 2>/dev/null || true	# $readmemh paths are relative to yosys' cwd
R=$PWD
SRC=$(for f in $SRC $TOPSRC "$@"; do printf '%s ' "$R/$f"; done)
(cd "$B" && yosys -q -l synth.log -p "read_verilog -sv -I$R/rtl/hdmi $SRC; \
	synth_xilinx -flatten -abc9 -arch xc7 -top $TOP; check -assert; stat; write_json top.json")
nextpnr-xilinx --chipdb "$DB" --xdc constraints/pynq_z1_hdmi.xdc --json "$B/top.json" \
	--fasm "$B/top.fasm" --seed "${SEED:-1}" >"$B/pnr.log" 2>&1 || { tail -30 "$B/pnr.log"; exit 1; }
fasm2frames --part "$PART" --db-root "$PRJXRAY_DB_DIR/zynq7" "$B/top.fasm" "$B/top.frames"
xc7frames2bit --part_file "$PRJXRAY_DB_DIR/zynq7/$PART/part.yaml" --part_name "$PART" \
	--frm_file "$B/top.frames" --output_file "$B/$TOP.bit"
grep -E "Max frequency for clock" "$B/pnr.log" | tail -8
grep -A40 "Device utilisation" "$B/pnr.log" | grep -vE ":\s+0/" | sed -n 2,20p
ls -l "$B/$TOP.bit"
