#!/bin/bash
# yosys synth_xilinx -flatten of p_me / p_s1's glue with the coarse search off
# and on: LUT / FF counts and the longest LUT path (ltp), as
# sim/h264/tools/r3b/synth.sh does (same script; here with a chparam, a
# 1.2 GB free-memory floor and the shared heavy-job lock).
#   sim/h264/tools/coarse_me/synth.sh          (after `source pynq/env.sh`)
# Output: build/h264/coarse/synth/<tag>.{stat,ltp,log}
set -e
ROOT=$(git rev-parse --show-toplevel)
OUT=$ROOT/build/h264/coarse/synth
LOCK=${LOCK:-/home/user/projects/fpga-video-mirror/build/todo_heavy.lock}
mkdir -p "$OUT"
RTL=$ROOT/rtl/h264
run() {     # tag top param files...
    local tag=$1 top=$2 par=$3; shift 3
    local files=""
    for f in "$@"; do files="$files $RTL/$f"; done
    cat > "$OUT/$tag.ys" <<EOT
read_verilog -I$RTL $files
${par:+chparam -set $par $top}
synth_xilinx -flatten -top $top
tee -o $OUT/$tag.stat stat
delete t:FD* t:RAM* t:SRL* t:IBUF t:OBUF t:BUFG
tee -o $OUT/$tag.ltp ltp
EOT
    local av=$(free -m | awk '/Mem:/{print $7}')
    if [ "$av" -lt 1200 ]; then echo "only $av MB available, not starting yosys"; exit 1; fi
    nice -n 19 flock "$LOCK" yosys -q -l "$OUT/$tag.log" -s "$OUT/$tag.ys" >/dev/null 2>&1
    echo "== $tag"
    grep -E "^ +[0-9]+ +(LUT|INV|FD|RAM|CARRY|DSP|SRL|MUXF)" "$OUT/$tag.stat" \
        | awk '{printf "%s=%s ", $2, $1; if ($2 ~ /^LUT/) l+=$1; if ($2 ~ /^FD/) f+=$1} END {print "\nLUT1-6 total", l, " FF total", f}'
    grep -i longest "$OUT/$tag.ltp"
}
# master's p_me, to show that COARSE = 0 synthesises to the same cells
mkdir -p "$OUT/master" && git -C "$ROOT" archive master rtl/h264/p/p_me.v | tar -x -C "$OUT/master"
RTL=$OUT/master/rtl/h264 run p_me_master p_me "" p/p_me.v
run p_me_off p_me "" p/p_me.v
run p_me_on p_me "COARSE 1" p/p_me.v
run p_coarse p_coarse "" p/p_coarse.v
