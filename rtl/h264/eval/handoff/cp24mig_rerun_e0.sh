#!/usr/bin/env bash
# rerun_e0.sh <cp24 dir> [extra nextpnr args]
# Routes cp24's finished P0 placement (out/P0/placed.json) with this package's nextpnr
# (fork lut-density-on-fast2 e9726a39 = cp24's code + parallel-nextpnr 0ebe08db router2 defaults).
# Same options as cp24's E0, plus the new router flags spelled out. Output: <cp24>/out/E0n/
# (collect.sh picks it up). Use it instead of the checkpoint migration when E0 has only just started:
# stop cp24's E0 first (it is the same routing problem; nothing of the placement is lost).
set -euo pipefail
M=$(cd "$(dirname "$0")" && pwd)
C=${1:?usage: rerun_e0.sh <cp24 dir> [extra args]}; shift
cd "$C"
[[ -f out/P0/placed.json ]] || { echo "out/P0/placed.json missing: P0 has not finished" >&2; exit 1; }
O=out/E0n; mkdir -p "$O"
export LD_LIBRARY_PATH=$PWD/bin/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
ARGS=(--json out/P0/placed.json --chipdb chipdb/chipdb-xc7z020clg400-1.bin --device xc7z020clg400-1 --seed 1
	-o xdc=inputs/clock.xdc --freq 90.91 --no-pack --no-place -o carry-trim=on --timing-allow-fail
	--router2-cong-mult 0.5 --router2-bb-budget
	--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 4
	--router2-heatmap "$O/hm" --write "$O/routed.json" -o fasm="$O/top.fasm" "$@")
echo "nextpnr-himbaechel ${ARGS[*]}" > "$O/cmd"
echo "$(date -Is) E0n start: $M/bin/nextpnr-himbaechel (pid follows)" | tee -a run.log
nice -n 5 "$M/bin/nextpnr-himbaechel" "${ARGS[@]}" > "$O/pnr.log" 2>&1 &
p=$!; echo "$p" > "$O/pid"; echo "E0n pid $p, log $O/pnr.log (tail -f it); this shell waits"
rc=0; wait "$p" || rc=$?; echo "$rc" > "$O/exit"
echo "$(date -Is) E0n end: exit $rc" | tee -a run.log
grep -E "Max frequency for clock" "$O/pnr.log" | tail -6 || true
