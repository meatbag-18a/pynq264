#!/usr/bin/env bash
# Summarise the jobs and pack results-<tag>.tgz: the ONE file to bring back. It holds the
# logs and summaries, the placed.json of every placement made here (for reload router
# runs) and the top.fasm of every variant that routed. routed.json files stay behind.
set -uo pipefail
cd "$(dirname "$0")"
TAG=$(cat TAG); S=summary; mkdir -p $S
export PRJXRAY_DB_DIR=$PWD/tools/db
{
printf '%-4s %-6s %-6s %-8s %-8s %-7s %-11s %-11s %s\n' var iters min@it min last routed placed_fmax routed_fmax "clock router [placer]"
for d in out/*/; do
	v=$(basename "$d"); [[ $v == P ]] && continue; [[ -f $d/pnr.log ]] || continue
	[[ $(grep -P "^$v\t" ROUTE_VARIANTS | cut -f3) == place ]] && continue   # placement-only: summary/place.txt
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
	v=$(basename "$d"); [[ $v == P ]] && continue; [[ -f $d/pnr.log ]] || continue
	grep -E "iter=|Max frequency|Program finished|ERROR" $d/pnr.log > $S/$v-router.txt 2>/dev/null
	last=$(ls $d/hm_congestion_by_wiretype_*.csv 2>/dev/null | sed -E 's/.*_([0-9]+)\.csv/\1/' | sort -n | tail -1)
	for it in 1 5 6 $last; do
		[[ -f $d/hm_congestion_by_wiretype_$it.csv ]] && python3 tools/heatmap.py $d/hm "$it" > $S/$v-heatmap-iter$it.txt 2>&1
	done
	[[ -f $d/top.fasm ]] && grep -q "Program finished normally" $d/pnr.log && {
		grep -A80 "Critical path report" $d/pnr.log | head -160 > $S/$v-timing.txt
		sha256sum $d/top.fasm > $S/$v-fasm.sha256; }
done
# every placement (job P and the placement-only variants): LUT density per 8x8 bin, LUT sites
placed=()
for d in out/*/; do
	v=$(basename "$d"); [[ -f $d/placed.json && -f $d/exit && $(cat $d/exit) == 0 ]] || continue
	[[ $v == P || $(grep -P "^$v\t" ROUTE_VARIANTS | cut -f3) == place ]] || continue
	[[ $v != P ]] && placed+=("$d"placed.json)
	[[ -f $S/$v-lut-density.txt ]] && continue
	python3 tools/pnr_index.py $d/placed.json $d/placed.pkl && python3 tools/lut_density.py $d/placed.pkl > $S/$v-lut-density.txt 2>&1
	python3 tools/lut_sites.py $d/placed.json > $S/$v-lut-sites.txt 2>&1
done
# placement-only variants: the lines run.log got when each ended, and the density maps side by side
if grep -qP '^[^#\t]+\t[^\t]*\tplace(\t|$)' ROUTE_VARIANTS; then
	for d in out/*/; do v=$(basename "$d")
		[[ $(grep -P "^$v\t" ROUTE_VARIANTS | cut -f3) == place ]] || continue
		echo "== $v: $(grep -P "^$v\t" ROUTE_VARIANTS | cut -f5), exit $(cat $d/exit 2>/dev/null), peak RSS $(cat $d/peak_rss_mb 2>/dev/null) MB"
		./run.sh _report "$d"; tail -1 $S/$v-lut-density.txt 2>/dev/null | sed "s/^/  $v: /"
	done > $S/place.txt
	cat $S/place.txt
fi
files=(run.log $S $(ls out/*/pnr.log out/*/cmd out/*/exit out/*/peak_rss_mb out/*/place_metrics.txt out/*/place_hops.txt 2>/dev/null))
files+=($(ls out/*/hm_*_{1,5,6}.csv 2>/dev/null))
# placements made here, and the bitstream source of every variant that routed
(( ${#placed[@]} )) && files+=("${placed[@]}")
for f in $(ls out/*/top.fasm 2>/dev/null); do
	grep -q "Program finished normally" "$(dirname "$f")/pnr.log" && { files+=("$f"); echo "routed: $f (in the tarball)"; }
done
rm -f placements-$TAG.tgz
tar czf results-$TAG.tgz "${files[@]}"
ls -la results-$TAG.tgz
echo "bring back this one file: results-$TAG.tgz"
exit 0
