#!/usr/bin/env bash
# Placement-only runs of the mode A draft top (build/mode_a_draft/top.json) to count the LUT
# positions actually occupied, with and without -o carry-trim=on.
#
#   rtl/h264/eval/carry/place_ab.sh [variant...]     variants: base trim (default both)
#
# Output build/carry/place_<variant>/: place.log (the fork's post-placement "LUT positions"
# line), placed.json, lut_sites.txt (its "placed:" line). One nextpnr at a time, nice 19,
# waits for 1.5 GB of MemAvailable.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
DB=build/chipdb/chipdb-xc7z020clg400-1.bin
J=build/mode_a_draft/top.json
X=build/mode_a_draft/top.xdc
export TMPDIR=$PWD/build/carry/tmp
wait_free() {
	while pgrep -f '[n]extpnr-himbaechel --json' >/dev/null ||
		(($(free -m | awk '/Mem:/{print $7}') < 1500)); do sleep 30; done
}
for v in "${@:-base trim}"; do
	for w in $v; do
		B=build/carry/place_$w
		mkdir -p "$B"
		a=""
		[[ $w == trim ]] && a="-o carry-trim=on"
		wait_free
		t0=$(date +%s)
		st=0
		# shellcheck disable=SC2086
		nice -n 19 nextpnr-xilinx --chipdb "$DB" --xdc "$X" --json "$J" --no-route \
			--write "$B/placed.json" --freq 71.67 --seed 1 --placer-heap-beta 0.5 $a \
			>"$B/place.log" 2>&1 || st=$?
		echo "$(date -Is) place $w (args '$a'): exit $st, wall $(($(date +%s) - t0)) s" | tee -a "$B/runs.txt"
		grep -E "LUT positions|Dropped" "$B/place.log" | tee -a "$B/runs.txt" || true
		wait_free
		nice -n 19 python3 rtl/h264/eval/lut_sites.py "$B/placed.json" >"$B/lut_sites.txt" || true
		grep -E "upper bound|placed:" "$B/lut_sites.txt" | tee -a "$B/runs.txt" || true
	done
done
