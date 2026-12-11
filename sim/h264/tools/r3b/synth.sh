#!/bin/bash
# R3b area/depth check: yosys synth_xilinx -flatten of one RTL top, RSS-capped.
#   sim/h264/tools/r3b/synth.sh [--rev REV] TOP TAG FILE...   (FILEs relative to rtl/h264)
# --rev REV synthesises rtl/h264 as of git revision REV (extracted with git archive).
# Env DEFS: extra read_verilog options (e.g. DEFS=-DFOO). Output in build/h264/r3b/:
# TAG.stat (yosys stat), TAG.ltp (longest LUT/CARRY4/MUXF path with FFs and RAMs
# removed, a depth proxy), TAG.log. Refuses to start below 2 GB available memory
# and kills yosys above 1.2 GB RSS (shared VM).
set -e
ROOTDIR=$(git rev-parse --show-toplevel)
OUT=$ROOTDIR/build/h264/r3b
mkdir -p "$OUT"
RTL=$ROOTDIR/rtl/h264
if [ "$1" = "--rev" ]; then
    REV=$2; shift 2
    RTL=$OUT/rev_$REV/rtl/h264
    if [ ! -d "$RTL" ]; then
        mkdir -p "$OUT/rev_$REV"
        git -C "$ROOTDIR" archive "$REV" rtl/h264 | tar -x -C "$OUT/rev_$REV"
    fi
fi
TOP=$1; TAG=$2; shift 2
AV=$(free -m | awk '/Mem:/{print $7}')
if [ "$AV" -lt 2000 ]; then echo "only $AV MB available, not starting yosys"; exit 1; fi
FILES=""
for f in "$@"; do FILES="$FILES $RTL/$f"; done
cat > "$OUT/$TAG.ys" <<EOT
read_verilog $DEFS -I$RTL $FILES
synth_xilinx -flatten -top $TOP
tee -o $OUT/$TAG.stat stat
delete t:FD* t:RAM* t:SRL* t:IBUF t:OBUF t:BUFG
tee -o $OUT/$TAG.ltp ltp
EOT
nice -n 19 yosys -q -l "$OUT/$TAG.log" -s "$OUT/$TAG.ys" >/dev/null 2>&1 &
P=$!; MAX=0
while kill -0 $P 2>/dev/null; do
    R=$(ps -o rss= -p $P 2>/dev/null | tr -d ' '); R=${R:-0}; [ "$R" -gt "$MAX" ] && MAX=$R
    if [ "$R" -gt 1200000 ]; then kill $P; echo "killed: RSS $R KB"; fi
    sleep 2
done
echo "== $TAG (peak RSS $((MAX/1024)) MB)"
grep -E "^ +[0-9]+ +(LUT|INV|FD|RAM|CARRY|DSP|SRL|MUXF)" "$OUT/$TAG.stat" \
    | awk '{printf "%s=%s ", $2, $1; if ($2 ~ /^LUT/) l+=$1} END {print "\nLUT1-6 total", l}'
grep -i longest "$OUT/$TAG.ltp"
