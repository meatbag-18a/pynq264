#!/bin/bash
# cone.sh TAG TOP "FILES" regprefix... : fan-in cone depth (ltp) of the D inputs of registers matching each pattern
ROOTDIR=/home/user/projects/fpga-video-mirror; OUT=$ROOTDIR/build/tmp_a4/syn
TAG=$1; TOP=$2; FILES=""; for f in $3; do FILES="$FILES ${RTLROOT:-$ROOTDIR/rtl}/$f"; done; shift 3
if [ ! -f $OUT/$TAG.il ] || [ -n "$FORCE" ]; then
nice -n 19 yosys -q -l $OUT/$TAG.cone.log -p "read_verilog -lib -specify +/xilinx/cells_sim.v; read_verilog -I$ROOTDIR/rtl/h264 $FILES; hierarchy -check -top $TOP; synth_xilinx -flatten -top $TOP; write_rtlil $OUT/$TAG.il" >/dev/null 2>&1 || { tail -5 $OUT/$TAG.cone.log; exit 1; }
fi
S="read_rtlil $OUT/$TAG.il; "
# registers stay (as cone end points) but lose their outputs' connection: cut at Q by renaming? simpler: per pattern, select D-cone up to FFs
for p in "$@"; do S="$S select -clear; tee -a $OUT/$TAG.cones ltp w:$p %ci:+FDRE[Q]:+FDSE[Q] %ci:+FDRE[D,CE,R]:+FDSE[D,CE,S] %ci*:-FDRE:-FDSE:-RAM32M:-RAM64M:-RAM128X1S:-SRL16E:-RAMB36E1:-RAMB18E1 ;"; done
rm -f $OUT/$TAG.cones
nice -n 19 yosys -q -p "$S" > /dev/null 2>&1
echo "(length includes the end flop: depth = length - 1)"
paste <(printf '%s\n' "$@") <(grep Longest $OUT/$TAG.cones | grep -o 'length=[0-9]*')
