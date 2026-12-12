#!/usr/bin/env bash
# Summarise the jobs and pack results-<tag>.tgz (small). Large routed.json /
# top.fasm files are only listed; bring top.fasm of any variant that routed.
set -uo pipefail
cd "$(dirname "$0")"
TAG=$(cat TAG); S=summary; mkdir -p $S
export PRJXRAY_DB_DIR=$PWD/tools/db
{
printf '%-4s %-6s %-6s %-8s %-8s %-7s %-11s %-11s %s\n' var iters min@it min last routed placed_fmax routed_fmax "clock router [placer]"
for d in out/*/; do
	v=$(basename "$d"); [[ $v == P ]] && continue; [[ -f $d/pnr.log ]] || continue
	c=$(grep -oE "iter=[0-9]+ wires=[0-9]+ overused=[0-9]+" $d/pnr.log | sed -E 's/iter=([0-9]+).*overused=([0-9]+)/\1 \2/' |
		awk '{if(NR==1||$2<m){m=$2;mi=$1} l=$2; it=$1} END{printf "%-6s %-6s %-8s %-8s", it, mi, m, l}')
	r=no; grep -q "Program finished normally" $d/pnr.log && [[ -f $d/top.fasm ]] && r=yes
	pf=$(grep -m1 "Max frequency" $d/pnr.log | grep -oE "[0-9.]+ MHz" | head -1)
	f=-; [[ $r == yes ]] && f=$(grep "Max frequency" $d/pnr.log | tail -1 | grep -oE "[0-9.]+ MHz" | head -1)
	printf '%-4s %s %-7s %-11s %-11s %s\n' "$v" "$c" $r "${pf:--}" "$f" "$(grep -P "^$v\t" ROUTE_VARIANTS | cut -f2,4,5 | tr '\t' ' ')"
done
} > $S/table.txt
cat $S/table.txt
# router iteration 1 per job, against the expected figure where the variants file has one
grep -E ": iteration 1: " run.log > $S/iter1.txt 2>/dev/null && cat $S/iter1.txt
for d in out/*/; do
	v=$(basename "$d"); [[ $v == P ]] && continue
	grep -E "iter=|Max frequency|Program finished|ERROR" $d/pnr.log > $S/$v-router.txt 2>/dev/null
	last=$(ls $d/hm_congestion_by_wiretype_*.csv 2>/dev/null | sed -E 's/.*_([0-9]+)\.csv/\1/' | sort -n | tail -1)
	for it in 1 5 6 $last; do
		[[ -f $d/hm_congestion_by_wiretype_$it.csv ]] && python3 tools/heatmap.py $d/hm "$it" > $S/$v-heatmap-iter$it.txt 2>&1
	done
	[[ -f $d/top.fasm ]] && grep -q "Program finished normally" $d/pnr.log && {
		grep -A80 "Critical path report" $d/pnr.log | head -160 > $S/$v-timing.txt
		sha256sum $d/top.fasm > $S/$v-fasm.sha256; }
done
if [[ -f out/P/placed.json && ! -f $S/P-lut-density.txt ]]; then
	python3 tools/pnr_index.py out/P/placed.json out/P/placed.pkl && python3 tools/lut_density.py out/P/placed.pkl > $S/P-lut-density.txt 2>&1
	python3 tools/lut_sites.py out/P/placed.json > $S/P-lut-sites.txt 2>&1
fi
files=(run.log $S $(ls out/*/pnr.log out/*/cmd out/*/peak_rss_mb out/P/place_metrics.txt out/P/place_hops.txt 2>/dev/null))
files+=($(ls out/*/hm_*_{1,5,6}.csv 2>/dev/null))
tar czf results-$TAG.tgz "${files[@]}"
ls -la results-$TAG.tgz
ls out/*/top.fasm 2>/dev/null | while read f; do grep -q "Program finished normally" "$(dirname $f)/pnr.log" && echo "routed: bring $f too"; done
exit 0
