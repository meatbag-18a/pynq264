#!/usr/bin/env bash
# Closure plan steps 1 and 2 (docs/phases/06b-results.md, Run 4 diagnosis).
# Runs up to three nextpnr jobs on the same netlist, seed and binary, so all
# three produce the identical placement; only the routing differs.
#   P  place only, write placed.json (LUT density per bin, post-placement Fmax)
#   A  CP#1: default router2 + --router2-heatmap; stopped after iteration 6
#      (run 4's overuse floor was at iteration 5)
#   B  CP#2: --router2-cong-mult 0.5 --router2-bb-expand-max 3 (+ heatmap);
#      runs to completion, or is stopped by the stop rule below
# Usage: ./run.sh            jobs P A B, concurrency chosen from cores/RAM
#        JOBS="A B" ./run.sh  a subset;  PARALLEL=1|2|3 to force concurrency
# Then:  ./collect.sh        -> results-<tag>.tgz to bring back
set -uo pipefail
cd "$(dirname "$0")"
HERE=$PWD
TAG=$(cat TAG)
JOBS=${JOBS:-P A B}
NICE=${NICE:-10}
export LD_LIBRARY_PATH=$HERE/bin/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
NP=$HERE/bin/nextpnr-himbaechel
FREQ=$(awk '/create_clock/{for(i=1;i<=NF;i++) if($i=="-period") printf "%.3f", 1000/$(i+1)}' inputs/clock.xdc)

sha256sum -c --quiet SHA256SUMS || { echo "checksum mismatch: package damaged" >&2; exit 1; }
"$NP" --version >/dev/null 2>&1 || { echo "the binary does not start (glibc too old? see README)" >&2; exit 1; }

if [[ -z ${PARALLEL:-} ]]; then
	cores=$(nproc); avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
	PARALLEL=1
	(( cores >= 4 && avail >= 4500 )) && PARALLEL=2
	(( cores >= 6 && avail >= 6500 )) && PARALLEL=3
fi
echo "$(date -Is) tag $TAG, jobs: $JOBS, concurrency $PARALLEL, clock ${FREQ} MHz" | tee -a run.log

common=(--json inputs/top.json --chipdb chipdb/chipdb-xc7z020clg400-1.bin --device xc7z020clg400-1
	-o xdc=inputs/clock.xdc --freq "$FREQ" --seed 1 $(cat PLACER_ARGS))

# watcher: stop rule for job $1, log $2, pid $3
watch_job() {
	local j=$1 L=$2 p=$3 vals r
	while kill -0 "$p" 2>/dev/null; do
		vals=$(grep -oE "iter=[0-9]+ wires=[0-9]+ overused=[0-9]+" "$L" 2>/dev/null |
			sed -E 's/iter=([0-9]+).*overused=([0-9]+)/\1 \2/')
		if [[ -n $vals ]]; then
			if [[ $j == A ]]; then
				r=$(echo "$vals" | awk '$1>=6{print "stop: iteration 6 reached (heatmaps written)"; exit}')
			else
				r=$(echo "$vals" | awk '{it=$1; ov=$2; if (NR>1 && ov>prev) up++; else up=0; prev=ov; if (ov<min||NR==1) min=ov}
				END {if (it>=40 && min>=500) print "stop: iteration " it ", minimum overuse " min " (not < 500)";
				     else if (up>=8) print "stop: overuse rising " up " iterations in a row, at iteration " it " (" ov ")"}')
			fi
			if [[ -n $r ]]; then echo "$(date -Is) $j: $r" | tee -a run.log; kill "$p"; return; fi
		fi
		sleep 10
	done
}

job() {
	local j=$1 O=out/$1; mkdir -p "$O"
	local args=("${common[@]}" -o place-metrics="$O/place_metrics.txt" -o place-metrics-paths=200
		-o place-metrics-hops="$O/place_hops.txt" -o place-metrics-hops-paths=40)
	case $j in
		P) args+=(--no-route --write "$O/placed.json") ;;
		A) args+=(--router2-heatmap "$O/hm") ;;
		B) args+=($(cat ROUTER_B_ARGS) --router2-heatmap "$O/hm" --write "$O/routed.json" -o fasm="$O/top.fasm") ;;
	esac
	echo "$(date -Is) $j start: nextpnr-himbaechel ${args[*]}" | tee -a run.log
	local t0=$SECONDS
	nice -n "$NICE" "$NP" "${args[@]}" >"$O/pnr.log" 2>&1 &
	local p=$!
	( while kill -0 "$p" 2>/dev/null; do
		awk '/VmHWM/{print int($2/1024)}' /proc/"$p"/status 2>/dev/null >"$O/peak_rss_mb.tmp" &&
			mv -f "$O/peak_rss_mb.tmp" "$O/peak_rss_mb"; sleep 5; done ) &
	[[ $j != P ]] && watch_job "$j" "$O/pnr.log" "$p" &
	wait "$p"; local st=$?
	echo "$(date -Is) $j end: exit $st, $((SECONDS - t0)) s, peak RSS $(cat "$O/peak_rss_mb" 2>/dev/null) MB" | tee -a run.log
	grep -E "Max frequency" "$O/pnr.log" | sed "s/^/  $j: /" | tee -a run.log
}

running=0
for j in $JOBS; do
	job "$j" &
	running=$((running + 1))
	if (( running >= PARALLEL )); then wait -n; running=$((running - 1)); fi
done
wait
echo "$(date -Is) all jobs done; now run ./collect.sh" | tee -a run.log
