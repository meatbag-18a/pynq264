#!/usr/bin/env bash
# Clock-by-clock equivalence of rtl/hdmi/rx_lane_align.v (eye map in LUT-RAM) and the previous
# version (sim/hdmi/tb/rx_lane_align_ref.v) under Icarus: tb/lane_align_eq_tb.v, one run per
# seed (lock, reset mid-scan, rescan, bit slip -> monitor rescan, relock, narrower eye).
#   sim/hdmi/lane_align_eq.sh [first_seed [count]]     default seeds 1..8
# Needs `source pynq/env.sh`. Exit status non-zero if any seed fails.
set -euo pipefail
cd "$(dirname "$0")/../.."
B=build/hdmi/lane_align_eq
mkdir -p "$B"
iverilog -g2012 -Irtl/hdmi -o "$B/eq.vvp" -s lane_align_eq_tb sim/hdmi/tb/lane_align_eq_tb.v \
	sim/hdmi/tb/rx_lane_align_ref.v rtl/hdmi/rx_lane_align.v rtl/hdmi/tmds_classify.v
s0=${1:-1}; n=${2:-8}; fail=0
for ((s = s0; s < s0 + n; s++)); do
	out=$(vvp -n "$B/eq.vvp" +seed=$s | grep -E "^(PASS|FAIL|MISMATCH)")
	echo "$out"
	grep -q "^PASS" <<<"$out" || fail=1
done
((fail == 0)) && echo "all seeds passed" || { echo "FAILED"; exit 1; }
