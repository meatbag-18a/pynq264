#!/usr/bin/env bash
# Summarise the jobs and pack what to bring back: results-<tag>.tgz (small).
# routed.json / top.fasm (large) are only listed; bring them separately if B routed.
set -uo pipefail
cd "$(dirname "$0")"
TAG=$(cat TAG); S=summary; mkdir -p $S
export PRJXRAY_DB_DIR=$PWD/tools/db
for j in A B; do
	[[ -f out/$j/pnr.log ]] || continue
	grep -E "iter=|Max frequency|Critical path|Program finished|ERROR" out/$j/pnr.log > $S/$j-router.txt
	last=$(ls out/$j/hm_congestion_by_wiretype_*.csv 2>/dev/null | sed -E 's/.*_([0-9]+)\.csv/\1/' | sort -n | tail -1)
	for it in 1 5 6 $last; do
		[[ -f out/$j/hm_congestion_by_wiretype_$it.csv ]] &&
			python3 tools/heatmap.py out/$j/hm "$it" > $S/$j-heatmap-iter$it.txt 2>&1
	done
done
if [[ -f out/P/placed.json ]]; then
	python3 tools/pnr_index.py out/P/placed.json out/P/placed.pkl && python3 tools/lut_density.py out/P/placed.pkl > $S/P-lut-density.txt 2>&1
	python3 tools/lut_sites.py out/P/placed.json > $S/P-lut-sites.txt 2>&1
fi
if [[ -f out/B/routed.json ]]; then
	grep -A60 "Max frequency" out/B/pnr.log | head -120 > $S/B-timing.txt
	sha256sum out/B/routed.json out/B/top.fasm > $S/B-routed.sha256
fi
files=(run.log $S out/*/pnr.log out/*/peak_rss_mb out/*/place_metrics.txt out/*/place_hops.txt)
for j in A B; do ls out/$j/hm_*_{1,5,6}.csv >/dev/null 2>&1 && files+=(out/$j/hm_*_{1,5,6}.csv); done
tar czf results-$TAG.tgz --ignore-failed-read "${files[@]}" 2>/dev/null
ls -la results-$TAG.tgz
[[ -f out/B/top.fasm ]] && echo "B routed: also bring out/B/top.fasm and out/B/routed.json (see summary/B-routed.sha256)"
exit 0
