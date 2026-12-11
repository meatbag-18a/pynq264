#!/bin/bash
# S1 alone, cycles/MB in steady state (s1_cyc_tb.v: 20x4 MBs, source always valid,
# records always taken, S2 "done" at once). Default: the working tree; with REV,
# s1_intra as of that git revision.   sim/h264/tools/r3b/s1_cyc.sh [REV]
set -e
ROOTDIR=$(git rev-parse --show-toplevel)
OUT=$ROOTDIR/build/h264/r3b/cyc; mkdir -p "$OUT"
if [ -n "$1" ]; then
    for f in s1_intra.v s1_sad64.v; do git -C "$ROOTDIR" show "$1:rtl/h264/s1/$f" > "$OUT/$f"; done
    SRC="$OUT/s1_intra.v $OUT/s1_sad64.v"
else
    SRC="$ROOTDIR/rtl/h264/s1/s1_intra.v $ROOTDIR/rtl/h264/s1/s1_sad64.v"
fi
iverilog -g2012 -o "$OUT/s1cyc.vvp" $SRC "$ROOTDIR/sim/h264/tools/r3b/s1_cyc_tb.v"
nice -n 19 vvp -n "$OUT/s1cyc.vvp" | grep -v finish
