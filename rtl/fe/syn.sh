#!/usr/bin/env bash
# Per-block yosys synthesis of the video front end (synth_xilinx -flatten -abc9, as
# rtl/top/blk_syn.sh) for cell counts and the longest combinational path in cells (ltp after
# removing the flip-flops, RAMs and DSPs; LUTs, CARRY4s and MUXFs count one each): no nextpnr.
#   rtl/fe/syn.sh                 # every block and fe_video
#   rtl/fe/syn.sh fe_csc fe_ds    # some
# Output: build/fe/syn/TOP.{stat,log,ltp}; prints LUT / FF / LUT-RAM / CARRY4 / RAMB / DSP / ltp.
# Run under the heavy-job lock: flock build/todo_heavy.lock rtl/fe/syn.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
O=$R/build/fe/syn
mkdir -p "$O"
F="$R/rtl/fe/fe_video.v $R/rtl/fe/fe_frame.v $R/rtl/fe/fe_csc.v $R/rtl/fe/fe_ds.v $R/rtl/fe/fe_pack.v
   $R/rtl/fe/fe_afifo.v $R/rtl/fe/fe_inwr.v $R/rtl/hdmi/sync_bits.v $R/rtl/hdmi/pts_sync.v"
TOPS=${*:-fe_frame fe_csc fe_ds fe_pack fe_afifo fe_inwr fe_video}
for TOP in $TOPS; do
	cat >"$O/$TOP.ys" <<EOT
read_verilog -lib -specify +/xilinx/cells_sim.v
read_verilog -sv -I$R/rtl/fe $(echo $F)
hierarchy -check -top $TOP
synth_xilinx -flatten -abc9 -arch xc7 -top $TOP
tee -o $O/$TOP.stat stat
delete t:FD* t:RAMB* t:DSP48E1 t:RAM32* t:RAM64* t:SRL*
tee -o $O/$TOP.ltp ltp
EOT
	(cd "$O" && nice -n 19 yosys -q -l "$TOP.log" -s "$TOP.ys") || { tail -5 "$O/$TOP.log"; exit 1; }
	echo "== $TOP"
	awk '$2 ~ /^(LUT[1-6]|FD|RAM|SRL|CARRY4|DSP48E1|MUXF)/ {printf "%s=%s ", $2, $1
		if ($2 ~ /^LUT/) l += $1; if ($2 ~ /^FD/) f += $1
		if ($2 ~ /^RAM32M/) lr += 4 * $1; else if ($2 ~ /^RAM64M/) lr += 4 * $1; else if ($2 ~ /^RAM(32|64)X1/) lr += $1; else if ($2 ~ /^RAM128/) lr += 2 * $1
		if ($2 ~ /^SRL/) lr += $1
		if ($2 == "RAMB36E1") b += 1 * $1; if ($2 == "RAMB18E1") b += 0.5 * $1; if ($2 == "DSP48E1") d += $1; if ($2 == "CARRY4") c += $1}
		END {printf "\nLUT %d  FF %d  LUT-RAM/SRL eq %d  CARRY4 %d  RAMB36 eq %.1f  DSP %d\n", l, f, lr, c, b, d}' "$O/$TOP.stat"
	grep -h 'Longest topological path' "$O/$TOP.ltp" || true
done
