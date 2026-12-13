#!/usr/bin/env bash
# Per-block yosys synthesis (synth_xilinx -flatten -abc9, as rtl/top/area.sh) of a module of the
# draft top's own parts, for cell counts: no nextpnr, well under 300 MB.
#   rtl/top/blk_syn.sh TOP TAG ["chparam args"] [extra yosys commands before synth]
#   e.g. rtl/top/blk_syn.sh fe_standin fe
#        rtl/top/blk_syn.sh cap_audio cap_st "-set EXT_ST 1 -set STATS 0"
#        rtl/top/blk_syn.sh enc_top enc_top      (the encoder half, h264_core as a black box;
#                                                  also enc_regs, enc_seq, enc_feeder, enc_axird,
#                                                  enc_axiwr, enc_nalwr)
# Reads rtl/top/fe_standin.v, rtl/ps7 (without the PS7 wrappers' tops), the rtl/hdmi helpers
# and rtl/enc (with a black box for h264_core). Output: build/top_blk/TAG.{stat,log,json}; prints LUT / FF / LUT-RAM / RAMB / DSP.
set -euo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
O=$R/build/top_blk
mkdir -p "$O"
TOP=$1; TAG=$2; CHP=${3:-}; PRE=${4:-}
F="$R/rtl/top/fe_standin.v $R/rtl/ps7/cap_fifo.v $R/rtl/ps7/gp0_split.v $R/rtl/ps7/axi_regif.v
   $R/rtl/ps7/cap_audio.v $R/rtl/hdmi/sync_bits.v $R/rtl/hdmi/cdc_hold.v $R/rtl/hdmi/hdmi_gp0_status.v
   $R/rtl/hdmi/tools/area/gp0_status_cost.v
   $(ls $R/rtl/enc/enc_*.v) $R/rtl/enc/syn/h264_core_bb.v"
cat >"$O/$TAG.ys" <<EOT
read_verilog -lib -specify +/xilinx/cells_sim.v
read_verilog -sv $(echo $F)
${CHP:+chparam $CHP $TOP}
hierarchy -check -top $TOP
$PRE
synth_xilinx -flatten -abc9 -arch xc7 -top $TOP
tee -o $O/$TAG.stat stat
write_json $O/$TAG.json
EOT
(cd "$O" && nice -n 19 yosys -q -l "$TAG.log" -s "$TAG.ys") || { tail -5 "$O/$TAG.log"; exit 1; }
echo "== $TAG ($TOP $CHP)"
awk '$2 ~ /^(LUT[1-6]|FD|RAM|SRL|CARRY4|DSP48E1|MUXF)/ {printf "%s=%s ", $2, $1
	if ($2 ~ /^LUT/) l += $1; if ($2 ~ /^FD/) f += $1
	if ($2 ~ /^RAM32M/) lr += 4 * $1; else if ($2 ~ /^RAM64M/) lr += 4 * $1; else if ($2 ~ /^RAM(32|64)X1/) lr += $1; else if ($2 ~ /^RAM128/) lr += 2 * $1
	if ($2 ~ /^SRL/) lr += $1
	if ($2 == "RAMB36E1") b += 1 * $1; if ($2 == "RAMB18E1") b += 0.5 * $1; if ($2 == "DSP48E1") d += $1; if ($2 == "CARRY4") c += $1}
	END {printf "\nLUT %d  FF %d  LUT-RAM/SRL eq %d  CARRY4 %d  RAMB36 eq %.1f  DSP %d\n", l, f, lr, c, b, d}' "$O/$TAG.stat"
