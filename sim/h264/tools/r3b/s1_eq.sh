#!/bin/bash
# Old-vs-new S1 comparison: s1_eq_tb.v (40 frames, random / smooth / flat content,
# QP 0..51, 1x1..5x3 MBs, random gaps) on s1_intra as of git revision REV (default
# 4e22ae0, pre-R3b) and on the working tree; every MB record, the three costs and
# each mode's SAD must be identical.   sim/h264/tools/r3b/s1_eq.sh [REV]
set -e
REV=${1:-4e22ae0}
ROOTDIR=$(git rev-parse --show-toplevel)
OUT=$ROOTDIR/build/h264/r3b/eq; mkdir -p "$OUT"
HERE=$ROOTDIR/sim/h264/tools/r3b
for f in s1_intra.v s1_sad64.v; do git -C "$ROOTDIR" show "$REV:rtl/h264/s1/$f" > "$OUT/base_$f"; done
# the pre-R3b S1 names its per-mode SADs i16sad / csad (BASE), R3b's acc
iverilog -g2012 -DBASE -DOUT="\"$OUT/base.txt\"" -o "$OUT/base.vvp" "$OUT/base_s1_intra.v" "$OUT/base_s1_sad64.v" "$HERE/s1_eq_tb.v"
iverilog -g2012 -DOUT="\"$OUT/new.txt\"" -o "$OUT/new.vvp" "$ROOTDIR/rtl/h264/s1/s1_intra.v" "$ROOTDIR/rtl/h264/s1/s1_sad64.v" "$HERE/s1_eq_tb.v"
nice -n 19 vvp -n "$OUT/base.vvp" >/dev/null
nice -n 19 vvp -n "$OUT/new.vvp" >/dev/null
echo "$(wc -l < "$OUT/new.txt") MBs"
cmp "$OUT/base.txt" "$OUT/new.txt" && echo "IDENTICAL"
