#!/usr/bin/env bash
# Synthesise the mode A draft top (as rtl/top/area.sh) with a yosys step inserted before
# synth_xilinx's `fine` step, then pack it like area.sh (STAGE=pack).
#
#   NAME=small4 STEP='techmap -D SMALL_ALU_MAX=4 -map <R>/rtl/h264/eval/carry/small_alu_map.v t:$alu' \
#     rtl/h264/eval/carry/synth_variant.sh
#
# Sources: rtl/h264 from build/mode_a_draft/rev_<REV> (as the baseline synth used), the capture
# design from build/carry/src (a git archive of HEAD, so concurrent edits elsewhere stay out).
# Output: build/carry/<NAME>/ (synth.ys, synth.log, top.json, summary.txt from area.sh).
# VARIANTS is passed to area.sh (default: the installed fork binary).
set -euo pipefail
cd "$(dirname "$0")/../../../.."
R=$PWD
REV=${REV:-b610d7d}
B=build/carry/$NAME
S=build/carry/src
mkdir -p "$B"
H=$(readlink -f build/mode_a_draft/rev_$REV/rtl/h264)
STEP=${STEP//<R>/$R}
HF=$(sed -n 's/^read_verilog -I[^ ]* //p' build/mode_a_draft/synth.ys)
CF=""
for f in $S/rtl/hdmi/*.v $S/rtl/hdmi/xil/*.v $S/rtl/ps7/*.v $S/rtl/hdmi/top/hdmi_rx_board.v; do CF="$CF $R/$f"; done
cp $S/rtl/hdmi/*.hex "$B/"
cat >"$B/synth.ys" <<EOT
read_verilog -sv -I$R/$S/rtl/hdmi $CF
read_verilog -I$H $HF
read_verilog -sv $R/$S/rtl/top/mode_a_draft_top.v
hierarchy -top mode_a_draft_top
delete t:\$assert
synth_xilinx -flatten -abc9 -arch xc7 -top mode_a_draft_top -run begin:fine
$STEP
synth_xilinx -flatten -abc9 -arch xc7 -top mode_a_draft_top -run fine:
check
tee -o synth.stat stat
write_json top.json
EOT
while av=$(free -m | awk '/Mem:/{print $7}'); ((av < 1500)); do echo "waiting: MemAvailable $av MB" >&2; sleep 30; done
t0=$(date +%s)
(cd "$B" && TMPDIR=$R/build/carry/tmp nice -n 19 yosys -q -l synth.log -s synth.ys)
echo "$(date -Is) synth $NAME: wall $(($(date +%s) - t0)) s" | tee -a "$B/runs.txt"
STAGE=pack OUT=$B VARIANTS=${VARIANTS:-"fork=pynq/opt/bin/nextpnr-himbaechel"} rtl/top/area.sh
