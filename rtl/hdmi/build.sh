#!/usr/bin/env bash
# Synthesise, place and route an HDMI (or PS7 gate) design for the PYNQ-Z1 (XC7Z020-1)
# with the open flow: yosys -> nextpnr-xilinx -> fasm2frames -> xc7frames2bit.
# Usage: rtl/hdmi/build.sh <top> [extra .v files...]
#   Needs `source pynq/env.sh` and build/chipdb/chipdb-xc7z020clg400-1.bin
#   (rtl/h264/eval/pnr.sh generates it). Outputs in build/hdmi/<top>/.
#   SEED=n picks the placer seed. Clocks the XDC does not constrain (PS7 FCLK0, BSCAN TCK)
#   are timed at FREQ MHz (default 100, FCLK0 after ps7_init).
#   OUT=<dir> writes there instead of build/hdmi/<top>/ (e.g. to keep a known-good image).
#   NEXTPNR_HIMBAECHEL_BIN=<binary> picks the nextpnr (pynq/opt/bin/nextpnr-xilinx shim; default
#   the PATH's nextpnr-himbaechel = the fork; the original openXC7 one is nextpnr-himbaechel.orig).
#   NEXTPNR_ARGS="..." adds nextpnr options (word-split), e.g. "--sdf $B/top.sdf -o region=b.txp.:176,15,183,35".
#   DB=<chipdb> picks another chipdb (default build/chipdb/chipdb-xc7z020clg400-1.bin). TX_BUFIO = 1
#   needs the one with BUFR bels, build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin
#   (docs/phases/data/tx-D.md): DB=bufr is short for it. The nextpnr-xilinx shim takes the device
#   from the file name, so any other name is linked as <tmp dir>/chipdb-xc7z020clg400-1.bin.
#   PARAMS='NAME=value ...' overrides top-level parameters (yosys chparam; strings quoted,
#   e.g. PARAMS='MMCM_BW="LOW"').
set -euo pipefail
cd "$(dirname "$0")/../.."
TOP=$1; shift
B=${OUT:-build/hdmi/$TOP}
PART=xc7z020clg400-1
DB=${DB:-build/chipdb/chipdb-$PART.bin}
[[ $DB == bufr ]] && DB=build/chipdb/chipdb-$PART-dspsdf-bufr.bin
if [[ $(basename "$DB") != chipdb-$PART.bin ]]; then
	L=$(mktemp -d "${TMPDIR:-/tmp}/chipdb.XXXXXX")
	ln -s "$(realpath "$DB")" "$L/chipdb-$PART.bin"
	DB=$L/chipdb-$PART.bin
fi
mkdir -p "$B"
rm -f "$B/$TOP.bit" "$B/top.frames"	# never leave a stale bitstream behind a failed build
SRC=$(ls rtl/hdmi/*.v rtl/hdmi/xil/*.v rtl/ps7/*.v 2>/dev/null | tr "\n" " " || true)
TOPSRC=$(ls rtl/hdmi/top/*.v rtl/ps7/top/*.v rtl/hdmi/spike/"$TOP".v 2>/dev/null | tr "\n" " " || true)
cp rtl/hdmi/*.hex "$B/" 2>/dev/null || true	# $readmemh paths are relative to yosys' cwd
R=$PWD
CHP=""
for kv in ${PARAMS:-}; do CHP="$CHP chparam -set ${kv%%=*} ${kv#*=} $TOP;"; done
SRC=$(for f in $SRC $TOPSRC "$@"; do printf '%s ' "$R/$f"; done)
(cd "$B" && yosys -q -l synth.log -p "read_verilog -sv -I$R/rtl/hdmi $SRC;$CHP \
	synth_xilinx -flatten -abc9 -arch xc7 -top $TOP; check -assert; stat; write_json top.json")
nextpnr-xilinx --chipdb "$DB" --xdc constraints/pynq_z1_hdmi.xdc --json "$B/top.json" \
	--fasm "$B/top.fasm" --freq "${FREQ:-100}" --seed "${SEED:-1}" ${NEXTPNR_ARGS:-} >"$B/pnr.log" 2>&1 || { tail -30 "$B/pnr.log"; exit 1; }
fasm2frames --part "$PART" --db-root "$PRJXRAY_DB_DIR/zynq7" "$B/top.fasm" "$B/top.frames"
xc7frames2bit --part_file "$PRJXRAY_DB_DIR/zynq7/$PART/part.yaml" --part_name "$PART" \
	--frm_file "$B/top.frames" --output_file "$B/$TOP.bit"
grep -E "Max frequency for clock" "$B/pnr.log" | tail -8
grep -A40 "Device utilisation" "$B/pnr.log" | grep -vE ":\s+0/" | sed -n 2,20p
ls -l "$B/$TOP.bit"
