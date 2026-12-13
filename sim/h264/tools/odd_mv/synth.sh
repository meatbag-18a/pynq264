#!/bin/bash
# Task Q2 area/depth check: yosys synth_xilinx -flatten of one RTL top with
# SYNTHESIS defined (the FDRE fanout copies) and optional parameter overrides.
#   sim/h264/tools/odd_mv/synth.sh TOP TAG "PARAM=VAL ..." FILE...   (FILEs relative to rtl/h264)
# Output in build/h264/odd_mv/synth/: TAG.stat, TAG.ltp (longest LUT/CARRY4/MUXF
# path with FFs, RAMs and DSPs removed), TAG.log. As tools/r3b/synth.sh, but
# with chparam and a 1.2 GB available-memory floor (shared VM); run it under
# flock build/todo_heavy.lock of the main checkout.
set -e
ROOTDIR=$(git rev-parse --show-toplevel)
OUT=$ROOTDIR/build/h264/odd_mv/synth
mkdir -p "$OUT"
RTL=${RTL_DIR:-$ROOTDIR/rtl/h264}       # RTL_DIR: another tree (e.g. git archive of master)
TOP=$1; TAG=$2; PARAMS=$3; shift 3
AV=$(free -m | awk '/Mem:/{print $7}')
if [ "$AV" -lt 1200 ]; then echo "only $AV MB available, not starting yosys"; exit 1; fi
FILES=""
for f in "$@"; do FILES="$FILES $RTL/$f"; done
CH=""
for p in $PARAMS; do CH="${CH}chparam -set ${p%%=*} ${p##*=} $TOP
"; done
cat > "$OUT/$TAG.ys" <<EOT
read_verilog -DSYNTHESIS $DEFS -I$RTL $FILES
${CH}synth_xilinx -flatten -top $TOP
tee -o $OUT/$TAG.stat stat
delete t:FD* t:RAM* t:SRL* t:DSP* t:IBUF t:OBUF t:BUFG
tee -o $OUT/$TAG.ltp ltp
EOT
nice -n 19 yosys -q -l "$OUT/$TAG.log" -s "$OUT/$TAG.ys" >/dev/null 2>&1 &
P=$!; MAX=0
while kill -0 $P 2>/dev/null; do
    R=$(ps -o rss= -p $P 2>/dev/null | tr -d ' '); R=${R:-0}; [ "$R" -gt "$MAX" ] && MAX=$R
    if [ "$R" -gt "${RSS_MAX_KB:-1200000}" ]; then kill $P; echo "killed: RSS $R KB"; fi
    sleep 2
done
echo "== $TAG (peak RSS $((MAX/1024)) MB)"
grep -E "^ +[0-9]+ +(LUT|INV|FD|RAM|CARRY|DSP|SRL|MUXF)" "$OUT/$TAG.stat" \
    | awk '{printf "%s=%s ", $2, $1; if ($2 ~ /^LUT/) l+=$1; if ($2 ~ /^FD/) f+=$1} END {print "\nLUT1-6 total", l, " FF total", f}'
[ -f "$OUT/$TAG.ltp" ] && grep -i longest "$OUT/$TAG.ltp"
true
