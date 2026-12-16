#!/usr/bin/env bash
# refine.sh <package dir> <cells.place> <out dir> <plan> [more nextpnr args]: bind a complete placement
# (-o place-from, from dump.sh or edit.py), run only the refinement, and measure it with -o place-metrics.
# The VM can do this (~2.5 min refinement, ~5 min in all, ~1.3 GB): under the heavy lock.
#   FOCUS=core (default): hdmi_in_clk at 12 ns and --freq 40 (FCLK0) so clk_core's paths lead the metrics
#           (its own target is unchanged); the placement it writes was refined for those relaxed clocks.
#   FOCUS=none: the package's real clocks: use it for a placement you ship (make_package.sh PLACED=).
#   PATHS=3000 worst paths in place_metrics.txt (paths.py groups them); DENSITY=0.72 (-o lut-density).
# Writes <out>/pnr.log, placed.json, place_metrics.txt, place_hops.txt; prints the clocks after placement.
set -euo pipefail
PKG=$(realpath "$1"); PF=$(realpath "$2"); O=$(realpath -m "$3"); PLAN=$4; shift 4
H=$(dirname "$(realpath "$0")"); R=$(realpath "$H/../../../..")
mkdir -p "$O"
XDC=$PKG/inputs/clock.xdc; FREQ=90.91
if [[ ${FOCUS:-core} == core ]]; then
	sed 's/-period 6.734/-period 12.000/' "$PKG/inputs/clock.xdc" > "$O/clock.xdc"; XDC=$O/clock.xdc; FREQ=40
fi
REG=$(python3 -I "$R/rtl/h264/eval/floorplan/plan.py" --args-all "$PLAN")
cd "$PKG"
TMPDIR=$O flock "$R/build/todo_heavy.lock" nice -n 19 bin/nextpnr-himbaechel --json inputs/top.json \
	--chipdb chipdb/chipdb-xc7z020clg400-1.bin --device xc7z020clg400-1 --seed 1 -o xdc="$XDC" --freq $FREQ \
	--placer-heap-beta 0.5 -o heap-patience=15 -o lut-density=${DENSITY:-0.72} $REG -o carry-trim=on \
	--timing-allow-fail -o place-metrics="$O/place_metrics.txt" -o place-metrics-paths=${PATHS:-3000} \
	-o place-metrics-hops="$O/place_hops.txt" -o place-metrics-hops-paths=400 --no-route --write "$O/placed.json" \
	-o place-from="$PF" "$@" > "$O/pnr.log" 2>&1 || { echo "refine.sh: nextpnr failed, see $O/pnr.log" >&2; tail -3 "$O/pnr.log" >&2; exit 1; }
grep -E "place-from:|Max frequency|wirelen = " "$O/pnr.log" | grep -vE "iteration #([0-9]*[1-46-9]|[0-9]*5[0-9]+)" | tail -8
