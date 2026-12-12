#!/bin/bash
# build/tmp_a4/syn.sh [--rev REV] TOP TAG FILE...  (FILEs relative to rtl/)
# per-block synth_xilinx -flatten: stat, ltp, json (for fanout counts)
set -e
ROOTDIR=/home/user/projects/fpga-video-mirror
OUT=$ROOTDIR/build/tmp_a4/syn
export TMPDIR=$ROOTDIR/build/tmp_a4
RTL=$ROOTDIR/rtl
if [ "$1" = "--rev" ]; then
    REV=$2; shift 2
    RTL=$OUT/rev_$REV/rtl
    if [ ! -d "$RTL" ]; then mkdir -p "$OUT/rev_$REV"; git -C "$ROOTDIR" archive "$REV" rtl | tar -x -C "$OUT/rev_$REV"; fi
fi
TOP=$1; TAG=$2; shift 2
FILES=""; for f in "$@"; do FILES="$FILES $RTL/$f"; done
cat > "$OUT/$TAG.ys" <<EOT
read_verilog -lib -specify +/xilinx/cells_sim.v
read_verilog $DEFS -I$RTL/h264 -I$RTL/hdmi $FILES
${PRE}
hierarchy -check -top $TOP
synth_xilinx -flatten ${SYNOPT} -top $TOP
tee -o $OUT/$TAG.stat stat
write_json $OUT/$TAG.json
delete t:FD* t:RAM* t:SRL* t:IBUF t:OBUF t:BUFG
tee -o $OUT/$TAG.ltp ltp
EOT
nice -n 19 yosys -q -l "$OUT/$TAG.log" -s "$OUT/$TAG.ys" >/dev/null 2>"$OUT/$TAG.time" || { tail -5 "$OUT/$TAG.log"; exit 1; }
echo "== $TAG"
grep -E "^ +[0-9]+ +(LUT|INV|FD|RAM|CARRY|DSP|SRL|MUXF)" "$OUT/$TAG.stat" \
    | awk '{printf "%s=%s ", $2, $1; if ($2 ~ /^LUT/) l+=$1; if ($2 ~ /^FD/) f+=$1} END {print "\nLUT1-6 total", l, " FF", f}'
grep -i longest "$OUT/$TAG.ltp"
