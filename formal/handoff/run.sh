#!/usr/bin/env bash
# Run the F2 formal jobs of this package (see README.md).
#   ./run.sh                      every task in TASKS
#   ./run.sh pack_arb ipred_sched:live ...   a subset (job, or job:task)
# Env: PARALLEL (default: min(cores, RAM / 4 GB)), NICE (default 10),
#      TSCALE (multiplies every timeout, default 1).
# Results: RESULTS.txt (one line per task), out/<job>_<task>/ (sby work
# dirs: logfile.txt, traces), out/<job>_<task>.log; results-<tag>.tgz.
set -uo pipefail
cd "$(dirname "$0")"
PKG=$(pwd)
TAG=$(cat TAG)
sha256sum --quiet -c SHA256SUMS || { echo "run.sh: checksum mismatch, package damaged" >&2; exit 1; }
export PATH="$PKG/bin:$PATH"
export LD_LIBRARY_PATH="$PKG/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export PYTHONPATH="$PKG/pylib${PYTHONPATH:+:$PYTHONPATH}"
export PKG NICE=${NICE:-10} TSCALE=${TSCALE:-1}
mem_gb=$(awk '/MemTotal/ {print int($2 / 1048576)}' /proc/meminfo)
par=$(( mem_gb / 4 )); (( par < 1 )) && par=1; (( par > $(nproc) )) && par=$(nproc)
PARALLEL=${PARALLEL:-$par}
command -v python3 >/dev/null || { echo "run.sh: python3 needed (sby)" >&2; exit 1; }
yosys -V >/dev/null || { echo "run.sh: bundled yosys does not start (glibc >= 2.41 needed)" >&2; exit 1; }

# task list (filtered by the arguments)
sel=()
while read -r job task tmin _; do
	[[ -z $job || $job == \#* ]] && continue
	if (( $# )); then
		ok=0
		for a in "$@"; do [[ $a == "$job" || $a == "$job:$task" ]] && ok=1; done
		(( ok )) || continue
	fi
	sel+=("$job $task $tmin")
done < TASKS
(( ${#sel[@]} )) || { echo "run.sh: no task selected" >&2; exit 1; }

mkdir -p out
run_one() {
	local job=$1 task=$2 tmin=$3 w="$PKG/out/${1}_$2" t0 t1 rc st verdict
	t0=$(date +%s)
	echo "$(date -Is) start $job $task (timeout $((tmin * TSCALE)) min)"
	(cd "$PKG/src/formal/$job" && timeout "$((tmin * TSCALE))m" nice -n "$NICE" \
		sby -f -d "$w" "$job.sby" "$task" > "$PKG/out/${job}_$task.log" 2>&1)
	rc=$?
	t1=$(date +%s)
	st=$(head -c 200 "$w/status" 2>/dev/null | head -1)
	case $rc in
		0)   verdict=OK ;;          # result matches the task's expectation (expect fail tasks failed)
		124) verdict=TIMEOUT ;;
		*)   verdict=FAIL ;;
	esac
	printf '%-12s %-16s %-8s sby_status=%-10s rc=%-3s %6ds\n' "$job" "$task" "$verdict" "${st:-none}" "$rc" "$((t1 - t0))" \
		| tee -a "$PKG/RESULTS.txt"
}
export -f run_one
echo "# $(date -Is) $TAG on $(hostname), $(nproc) cores, ${mem_gb} GB, PARALLEL=$PARALLEL" >> RESULTS.txt
printf '%s\n' "${sel[@]}" | xargs -P "$PARALLEL" -L 1 bash -c 'run_one $0 $1 $2'
echo "all tasks done; see RESULTS.txt"
tar czf "results-$TAG.tgz" RESULTS.txt out/*.log $(ls -d out/*/ 2>/dev/null | sed 's:/$::' | while read -r d; do
	ls "$d"/logfile.txt "$d"/status "$d"/engine_*/*.vcd "$d"/engine_*/*.yw 2>/dev/null; done)
echo "results-$TAG.tgz written"
